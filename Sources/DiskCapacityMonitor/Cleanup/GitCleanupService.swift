import Foundation

/// A local branch whose exact tip is eligible for cleanup.
struct GitCleanupBranch: Equatable {
    let name: String
    let commit: String
}

/// A read-only cleanup preview for one shared Git object store.
struct GitCleanupRepository: Identifiable {
    let directory: URL
    let commonDirectory: URL
    let defaultReference: String?
    let branches: [GitCleanupBranch]
    let retainedBranchCount: Int
    let lfsDirectory: URL?
    let lfsPreview: String

    var id: String { commonDirectory.path }
}

/// Inspects explicitly selected repositories and performs confirmed, local-only maintenance.
struct GitCleanupService {
    typealias Command = (URL, [String]) throws -> ShellResult

    private let command: Command

    init(command: @escaping Command = GitCleanupService.execute) {
        self.command = command
    }

    /// Builds previews without changing refs or cached objects, deduplicating linked worktrees.
    func inspect(_ directories: [URL]) throws -> [GitCleanupRepository] {
        var seen: Set<String> = []
        var repositories: [GitCleanupRepository] = []
        for directory in directories {
            let root = try checked(directory, ["rev-parse", "--show-toplevel"]).standardOutput.gitLine
            let repository = URL(fileURLWithPath: root).resolvingSymlinksInPath()
            let common = try commonDirectory(in: repository)
            guard seen.insert(common.path).inserted else { continue }

            let defaultReference = try defaultReference(in: repository)
            let protected = try protectedBranches(in: repository, defaultReference: defaultReference)
            let allBranches = try checked(repository, ["for-each-ref", "--format=%(refname:short)", "refs/heads"])
                .standardOutput.split(separator: "\n").map(String.init)
            var branches: [GitCleanupBranch] = []
            if let defaultReference {
                let merged = try checked(repository, [
                    "for-each-ref", "--merged=\(defaultReference)",
                    "--format=%(refname)%09%(objectname)", "refs/heads",
                ])
                for line in merged.standardOutput.split(separator: "\n") {
                    let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                    guard parts.count == 2, parts[0].hasPrefix("refs/heads/") else { continue }
                    let name = String(parts[0].dropFirst("refs/heads/".count))
                    guard !protected.contains(name), !Self.isProtectedName(name) else { continue }
                    branches.append(GitCleanupBranch(name: name, commit: parts[1]))
                }
            }

            var lfsDirectory: URL?
            var lfsPreview = "Git LFS is unavailable; its cache will be left untouched."
            let environment = try git(repository, ["lfs", "env"])
            if environment.succeeded {
                if let cache = Self.standardLFSDirectory(environment.standardOutput, common: common) {
                    let remote = try git(repository, ["remote", "get-url", "origin"])
                    if remote.succeeded {
                        let preview = try git(repository, Self.lfsArguments(dryRun: true))
                        if preview.succeeded {
                            lfsDirectory = cache
                            lfsPreview = preview.standardOutput.trimmed
                            if !preview.standardError.trimmed.isEmpty {
                                lfsPreview += "\n" + preview.standardError.trimmed
                            }
                        } else {
                            lfsPreview = "LFS verification failed; its cache will be left untouched.\n"
                                + preview.standardError.trimmed
                        }
                    } else {
                        lfsPreview = "No origin remote; the LFS cache will be left untouched."
                    }
                } else {
                    lfsPreview = "LFS cleanup requires repository-local storage and an HTTP(S) verification endpoint. Shared, symlinked, or file-transfer caches are kept."
                }
            }

            repositories.append(GitCleanupRepository(
                directory: repository,
                commonDirectory: common,
                defaultReference: defaultReference,
                branches: branches,
                retainedBranchCount: allBranches.count - branches.count,
                lfsDirectory: lfsDirectory,
                lfsPreview: lfsPreview
            ))
        }
        return repositories
    }

    /// Revalidates previewed branch tips and worktrees before deleting refs and pruning verified objects.
    func clean(
        _ repositories: [GitCleanupRepository],
        removeMergedBranches: Bool,
        runMaintenance: Bool
    ) -> CleanupResult {
        var bytes: Int64 = 0
        var summaries: [String] = []
        var errors: [String] = []
        var seen: Set<String> = []
        for repository in repositories {
            guard seen.insert(repository.id).inserted else { continue }
            let before = FileSystemUtility.directorySize(at: repository.commonDirectory)
            var lines = [repository.directory.path]
            do {
                guard try commonDirectory(in: repository.directory) == repository.commonDirectory else {
                    throw GitCleanupError("The repository's Git directory changed. Scan again before cleaning.")
                }
                var removed = 0
                if removeMergedBranches, let target = repository.defaultReference {
                    for branch in repository.branches {
                        let protected = try protectedBranches(in: repository.directory, defaultReference: target)
                        guard !protected.contains(branch.name), !Self.isProtectedName(branch.name) else {
                            lines.append("Kept \(branch.name): it is now protected or checked out.")
                            continue
                        }
                        let current = try git(repository.directory, ["rev-parse", "--verify", "refs/heads/\(branch.name)"])
                        guard current.succeeded, current.standardOutput.trimmed == branch.commit else {
                            lines.append("Kept \(branch.name): its tip changed since the preview.")
                            continue
                        }
                        guard try git(repository.directory, [
                            "merge-base", "--is-ancestor", branch.commit, target,
                        ]).succeeded else {
                            lines.append("Kept \(branch.name): it is no longer proven merged.")
                            continue
                        }
                        // The expected old value prevents deleting a concurrently advanced branch.
                        try checked(repository.directory, [
                            "update-ref", "-d", "refs/heads/\(branch.name)", branch.commit,
                        ])
                        removed += 1
                        _ = try git(repository.directory, ["config", "--remove-section", "branch.\(branch.name)"])
                    }
                }
                lines.append("Removed \(removed) fully merged local branch\(removed == 1 ? "" : "es").")

                if let cache = repository.lfsDirectory {
                    let environment = try checked(repository.directory, ["lfs", "env"])
                    guard Self.standardLFSDirectory(
                        environment.standardOutput, common: repository.commonDirectory
                    ) == cache else {
                        throw GitCleanupError("LFS storage changed. Its cache was not pruned.")
                    }
                    let result = try checked(repository.directory, Self.lfsArguments(dryRun: false))
                    lines.append(result.standardOutput.trimmed)
                    if !result.standardError.trimmed.isEmpty { lines.append(result.standardError.trimmed) }
                } else {
                    lines.append(repository.lfsPreview)
                }

                if runMaintenance {
                    let objects = repository.commonDirectory.appendingPathComponent("objects", isDirectory: true)
                    let objectBytes = FileSystemUtility.directorySize(at: objects)
                    let capacity = try repository.commonDirectory.resourceValues(
                        forKeys: [.volumeAvailableCapacityForImportantUsageKey]
                    ).volumeAvailableCapacityForImportantUsage ?? 0
                    let headroom = max(512 * 1_024 * 1_024, objectBytes > Int64.max / 2 ? Int64.max : objectBytes * 2)
                    if objects.resolvingSymlinksInPath().path != objects.standardizedFileURL.path {
                        lines.append("Skipped Git maintenance: the object store is symlinked and may be shared.")
                    } else if capacity > headroom {
                        try checked(repository.directory, ["prune-packed"])
                        try checked(repository.directory, ["-c", "gc.autoDetach=false", "gc", "--auto"])
                        lines.append("Normal Git maintenance completed; usual history retention was preserved.")
                    } else {
                        lines.append("Skipped Git repacking: insufficient temporary disk space.")
                    }
                }
            } catch {
                errors.append("\(repository.directory.path): \(error.localizedDescription)")
            }
            bytes += max(0, before - FileSystemUtility.directorySize(at: repository.commonDirectory))
            summaries.append(lines.filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        return CleanupResult(bytesReclaimed: bytes, summary: summaries.joined(separator: "\n\n"), errors: errors)
    }

    /// Runs Git without a shell or interactive credential prompts.
    static func execute(in directory: URL, arguments: [String]) throws -> ShellResult {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_ASKPASS"] = "/usr/bin/false"
        environment["SSH_ASKPASS"] = "/usr/bin/false"
        environment["GCM_INTERACTIVE"] = "Never"
        environment["GIT_SSH_COMMAND"] = "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15"
        environment["LC_ALL"] = "C"
        return try Shell.run("/usr/bin/env", [
            "git", "-c", "credential.interactive=never",
            "-c", "http.lowSpeedLimit=1", "-c", "http.lowSpeedTime=30",
            "-C", directory.path,
        ] + arguments, environment: environment)
    }

    private func git(_ directory: URL, _ arguments: [String]) throws -> ShellResult {
        try Task.checkCancellation()
        let result = try command(directory, arguments)
        try Task.checkCancellation()
        return result
    }

    @discardableResult
    private func checked(_ directory: URL, _ arguments: [String]) throws -> ShellResult {
        let result = try git(directory, arguments)
        guard result.succeeded else {
            throw GitCleanupError(result.standardError.trimmed.isEmpty
                ? "Git failed with exit code \(result.exitCode)." : result.standardError.trimmed)
        }
        return result
    }

    private func commonDirectory(in repository: URL) throws -> URL {
        let path = try checked(repository, [
            "rev-parse", "--path-format=absolute", "--git-common-dir",
        ]).standardOutput.gitLine
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }

    private func defaultReference(in repository: URL) throws -> String? {
        let symbolic = try git(repository, ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"])
        if symbolic.succeeded {
            let ref = symbolic.standardOutput.trimmed
            if try git(repository, ["rev-parse", "--verify", "\(ref)^{commit}"]).succeeded { return ref }
        }
        let remote = try git(repository, ["ls-remote", "--symref", "origin", "HEAD"])
        guard remote.succeeded,
              let line = remote.standardOutput.split(separator: "\n").first(where: { $0.hasPrefix("ref: refs/heads/") }),
              let name = line.split(separator: "\t").first?.dropFirst("ref: refs/heads/".count) else { return nil }
        let ref = "refs/remotes/origin/\(name)"
        return try git(repository, ["rev-parse", "--verify", "\(ref)^{commit}"]).succeeded ? ref : nil
    }

    private func protectedBranches(in repository: URL, defaultReference: String?) throws -> Set<String> {
        let worktrees = try checked(repository, ["worktree", "list", "--porcelain"])
        var protected = Set(worktrees.standardOutput.split(separator: "\n").compactMap { line -> String? in
            guard line.hasPrefix("branch refs/heads/") else { return nil }
            return String(line.dropFirst("branch refs/heads/".count))
        })
        if let defaultReference, defaultReference.hasPrefix("refs/remotes/origin/") {
            protected.insert(String(defaultReference.dropFirst("refs/remotes/origin/".count)))
        }
        return protected
    }

    private static func isProtectedName(_ name: String) -> Bool {
        let lowercased = name.lowercased()
        return ["main", "master", "develop", "development", "trunk"].contains(lowercased)
            || ["release/", "releases/", "backup/"].contains(where: lowercased.hasPrefix)
    }

    private static func standardLFSDirectory(_ environment: String, common: URL) -> URL? {
        let lines = environment.split(separator: "\n")
        let endpointLine = lines.first(where: { $0.hasPrefix("Endpoint (origin)=") })
            ?? lines.first(where: { $0.hasPrefix("Endpoint=") })
        guard let endpointLine,
            let endpoint = endpointLine.split(separator: "=", maxSplits: 1).last?.split(separator: " ").first,
            let scheme = URL(string: String(endpoint))?.scheme,
            ["https", "http"].contains(scheme),
            let line = lines.first(where: { $0.hasPrefix("LocalMediaDir=") }) else {
            return nil
        }
        let reported = URL(fileURLWithPath: String(line.dropFirst("LocalMediaDir=".count))).standardizedFileURL
        let expected = common.appendingPathComponent("lfs/objects", isDirectory: true).standardizedFileURL
        guard reported.path == expected.path,
              expected.resolvingSymlinksInPath().path == expected.path else { return nil }
        return expected
    }

    private static func lfsArguments(dryRun: Bool) -> [String] {
        ["-c", "lfs.fetchexclude=", "-c", "lfs.pruneremotetocheck=origin", "lfs", "prune"]
            + (dryRun ? ["--dry-run"] : [])
            + ["--verify-remote", "--verify-unreachable", "--when-unverified=continue"]
    }
}

private struct GitCleanupError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var gitLine: String { hasSuffix("\n") ? String(dropLast()) : self }
}
