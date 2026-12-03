import Darwin
import Foundation

enum DerivedDataMode: String, CaseIterable {
    case smart = "Smart"
    case total = "Total"
}

enum DerivedDataClassification: String {
    case protected = "Protected"
    case stale = "Stale"
    case ambiguous = "Ambiguous"
}

struct DerivedDataEntry: Identifiable {
    let url: URL
    let identity: DerivedDataFileSystem.Identity
    let workspace: URL?
    let metadata: Data?
    let classification: DerivedDataClassification
    let reason: String
    let sizeBytes: Int64?

    var id: String { url.lastPathComponent }
}

struct DerivedDataSnapshot {
    let location: URL
    let root: URL
    let identity: DerivedDataFileSystem.Identity?
    let entries: [DerivedDataEntry]
}

struct DerivedDataProgress {
    let processed: Int
    let total: Int
    let currentItem: String?
}

struct DerivedDataOutcome {
    enum Status { case deleted, skipped, failed }
    let name: String
    let status: Status
    let message: String
}

struct DerivedDataReport {
    var outcomes: [DerivedDataOutcome] = []
    var estimatedBytesRemoved: Int64 = 0
    var notStarted = 0

    func count(_ status: DerivedDataOutcome.Status) -> Int {
        outcomes.filter { $0.status == status }.count
    }

    var summary: String {
        "\(count(.deleted)) deleted, \(count(.skipped)) skipped, \(count(.failed)) failed, \(notStarted) not started."
    }
}

struct DerivedDataCleanup {
    typealias Command = (URL, [String]) throws -> ShellResult

    private let command: Command
    private let remove: (Int32, String, DerivedDataFileSystem.Identity) throws -> Void

    init(
        command: @escaping Command = GitCleanupService.execute,
        remove: @escaping (Int32, String, DerivedDataFileSystem.Identity) throws -> Void = DerivedDataFileSystem.remove
    ) {
        self.command = command
        self.remove = remove
    }

    func scan(at location: URL) throws -> DerivedDataSnapshot {
        let root = location.resolvingSymlinksInPath().standardizedFileURL
        try validateRoot(root)
        guard let identity = try DerivedDataFileSystem.identity(at: root) else {
            return DerivedDataSnapshot(location: location, root: root, identity: nil, entries: [])
        }
        let descriptor = try DerivedDataFileSystem.openDirectory(root)
        defer { close(descriptor) }
        let urls = try DerivedDataFileSystem.names(in: descriptor).sorted().map {
            root.appendingPathComponent($0)
        }
        let records = try urls.map { url -> Record in
            try Task.checkCancellation()
            guard let identity = try DerivedDataFileSystem.identity(at: url) else {
                throw DerivedDataError("Contents changed during the scan. Scan again.")
            }
            return record(url, identity: identity)
        }
        let checkouts = try discover(records.compactMap(\.workspace))
        guard !checkouts.roots.contains(where: { Self.contains(root, $0.url) }) else {
            throw DerivedDataError("The configured Derived Data location contains a source checkout.")
        }
        let entries = try records.map { record in
            try Task.checkCancellation()
            let classification = classify(record, checkouts: checkouts)
            let size = try? DerivedDataFileSystem.measure(
                parent: descriptor, name: record.url.lastPathComponent, device: identity.device
            )
            return DerivedDataEntry(
                url: record.url, identity: record.identity, workspace: record.workspace,
                metadata: record.metadata, classification: classification.0,
                reason: classification.1, sizeBytes: size
            )
        }
        guard try DerivedDataFileSystem.identity(at: root) == identity else {
            throw DerivedDataError("The Derived Data location changed during the scan.")
        }
        return DerivedDataSnapshot(location: location, root: root, identity: identity, entries: entries)
    }

    func clean(
        _ snapshot: DerivedDataSnapshot,
        selection: Set<String>,
        mode: DerivedDataMode,
        shouldStop: () -> Bool = { false },
        progress: (DerivedDataProgress) async -> Void = { _ in }
    ) async -> DerivedDataReport {
        let entries = snapshot.entries.filter { selection.contains($0.id) }
        var report = DerivedDataReport(notStarted: entries.count)
        await progress(DerivedDataProgress(processed: 0, total: entries.count, currentItem: nil))
        for entry in entries {
            if shouldStop() || Task.isCancelled { break }
            await progress(
                DerivedDataProgress(
                    processed: report.outcomes.count, total: entries.count, currentItem: entry.id
                ))
            var status: DerivedDataOutcome.Status = .skipped
            var message = ""
            do {
                try validateRoot(snapshot.root)
                guard snapshot.location.resolvingSymlinksInPath().standardizedFileURL == snapshot.root,
                    let rootIdentity = snapshot.identity,
                    try DerivedDataFileSystem.identity(at: snapshot.root) == rootIdentity,
                    entry.url.deletingLastPathComponent() == snapshot.root
                else {
                    throw DerivedDataError("Location changed or entry is outside the approved root. Scan again.")
                }
                guard let identity = try DerivedDataFileSystem.identity(at: entry.url) else {
                    throw DerivedDataError("Already missing; nothing removed.")
                }
                guard identity == entry.identity else {
                    throw DerivedDataError("Entry replaced since review. Scan again.")
                }
                if identity.isDirectory { try validateRoot(entry.url) }
                let current = record(entry.url, identity: identity)
                let checkouts = try discover(
                    snapshot.entries.compactMap(\.workspace) + [current.workspace].compactMap { $0 })
                guard !checkouts.roots.contains(where: { Self.contains(entry.url, $0.url) }) else {
                    throw DerivedDataError("Entry contains a source checkout; refusing removal.")
                }
                if mode == .smart {
                    let classification = classify(current, checkouts: checkouts)
                    guard entry.classification != .protected, classification.0 != .protected else {
                        throw DerivedDataError("Protected by a live checkout/worktree.")
                    }
                    guard current.metadata == entry.metadata,
                        classification.0 == entry.classification,
                        classification.1 == entry.reason
                    else {
                        throw DerivedDataError("Ownership evidence changed. Scan again before deleting.")
                    }
                }
                if shouldStop() || Task.isCancelled { break }
                let descriptor = try DerivedDataFileSystem.openDirectory(snapshot.root)
                defer { close(descriptor) }
                guard try DerivedDataFileSystem.identity(descriptor) == rootIdentity else {
                    throw DerivedDataError("Location changed. Scan again.")
                }
                status = .failed
                try remove(descriptor, entry.id, entry.identity)
                status = .deleted
                report.estimatedBytesRemoved += entry.sizeBytes ?? 0
            } catch {
                message = error.localizedDescription
            }
            report.outcomes.append(DerivedDataOutcome(name: entry.id, status: status, message: message))
            report.notStarted -= 1
            await progress(
                DerivedDataProgress(
                    processed: report.outcomes.count, total: entries.count, currentItem: nil
                ))
        }
        return report
    }

    private struct Record {
        let url: URL
        let identity: DerivedDataFileSystem.Identity
        let workspace: URL?
        let metadata: Data?
    }

    private struct Checkouts {
        var roots: [(url: URL, description: String)] = []
        var uncertain: [URL] = []
    }

    private func record(_ url: URL, identity: DerivedDataFileSystem.Identity) -> Record {
        var data: Data?
        var workspace: URL?
        let plist = url.appendingPathComponent("info.plist")
        if identity.isDirectory,
            let info = try? DerivedDataFileSystem.identity(at: plist),
            info.isRegularFile,
            let attributes = try? FileManager.default.attributesOfItem(atPath: plist.path),
            (attributes[.size] as? NSNumber)?.intValue ?? Int.max < 1_048_576
        {
            data = try? Data(contentsOf: plist)
            if let data,
                let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                let raw = dictionary["WorkspacePath"] as? String,
                raw.hasPrefix("/"), !raw.contains("\0")
            {
                workspace = URL(fileURLWithPath: raw).standardizedFileURL
            }
        }
        return Record(url: url, identity: identity, workspace: workspace, metadata: data)
    }

    private func discover(_ workspaces: [URL]) throws -> Checkouts {
        var result = Checkouts()
        var seen: Set<String> = []
        for workspace in Set(workspaces) {
            try Task.checkCancellation()
            guard let ancestor = sourceState(workspace).ancestor else {
                result.uncertain.append(workspace)
                continue
            }
            do {
                let top = try command(ancestor, ["rev-parse", "--show-toplevel"])
                guard top.succeeded else {
                    if !top.standardError.contains("not a git repository") || hasGitMarker(above: ancestor) {
                        result.uncertain.append(workspace)
                    }
                    continue
                }
                let topPath = Self.outputPath(top.standardOutput)
                guard topPath.hasPrefix("/"), !topPath.contains("\0") else {
                    result.uncertain.append(workspace)
                    continue
                }
                let checkout = Self.canonical(URL(fileURLWithPath: topPath))
                defer {
                    if !result.roots.contains(where: { $0.url == checkout }) {
                        result.roots.append((checkout, "Live checkout"))
                    }
                }
                let common = try command(checkout, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
                guard common.succeeded else {
                    result.uncertain.append(workspace)
                    continue
                }
                let commonPath = Self.outputPath(common.standardOutput)
                guard commonPath.hasPrefix("/"), !commonPath.contains("\0") else {
                    result.uncertain.append(checkout)
                    continue
                }
                guard seen.insert(commonPath).inserted else { continue }
                let listing = try command(checkout, ["worktree", "list", "--porcelain", "-z"])
                guard listing.succeeded else {
                    result.uncertain.append(checkout)
                    continue
                }
                for block in listing.standardOutput.components(separatedBy: "\0\0") {
                    let fields = block.components(separatedBy: "\0")
                    guard let path = fields.first, path.hasPrefix("worktree "),
                        !fields.contains("bare")
                    else { continue }
                    let rawPath = String(path.dropFirst(9))
                    guard rawPath.hasPrefix("/") else { continue }
                    let url = Self.canonical(URL(fileURLWithPath: rawPath))
                    let state = sourceState(url)
                    if state.missing || state.issue != nil {
                        if state.issue != nil { result.uncertain.append(url) }
                        continue
                    }
                    let branch = fields.first { $0.hasPrefix("branch refs/heads/") }
                        .map { String($0.dropFirst(18)) }
                    let label = fields.contains("detached") ? "Detached HEAD" : (branch ?? "Live checkout")
                    result.roots.append((url, label))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.uncertain.append(workspace)
            }
        }
        return result
    }

    private func classify(_ record: Record, checkouts: Checkouts) -> (DerivedDataClassification, String) {
        guard record.identity.isDirectory else {
            return (.ambiguous, "Loose file or symbolic link; ownership is unknown.")
        }
        guard let workspace = record.workspace else {
            return (.ambiguous, "Shared cache or missing/unsupported info.plist ownership metadata.")
        }
        let path = Self.canonical(workspace)
        if let checkout = checkouts.roots.first(where: { Self.contains($0.url, path) }) {
            return (.protected, "\(checkout.description): \(checkout.url.path)")
        }
        let state = sourceState(workspace)
        if let issue = state.issue { return (.ambiguous, issue) }
        if checkouts.uncertain.contains(where: {
            Self.contains(Self.canonical($0), path) || $0 == workspace
        }) {
            return (.ambiguous, "Git checkout/worktree discovery was incomplete.")
        }
        if state.missing {
            return (.stale, "Recorded workspace no longer exists outside any discovered live checkout.")
        }
        return (.ambiguous, "Source exists but could not be mapped to a Git checkout.")
    }

    private func sourceState(_ source: URL) -> (ancestor: URL?, missing: Bool, issue: String?) {
        var cursor = source.standardizedFileURL
        var missing = false
        while true {
            var info = stat()
            if stat(cursor.path, &info) == 0 {
                let directory = (info.st_mode & S_IFMT) == S_IFDIR ? cursor : cursor.deletingLastPathComponent()
                guard access(directory.path, R_OK | X_OK) == 0 else {
                    return (nil, missing, "Source path is inaccessible.")
                }
                if source.pathComponents.count > 2, source.pathComponents[1] == "Volumes" {
                    let expected = URL(fileURLWithPath: "/Volumes").appendingPathComponent(source.pathComponents[2])
                    let volume = try? directory.resourceValues(forKeys: [.volumeURLKey]).volume
                    guard let volume, volume.resolvingSymlinksInPath() == expected.resolvingSymlinksInPath() else {
                        return (nil, missing, "Source volume is not mounted or cannot be verified.")
                    }
                }
                return (directory, missing, nil)
            }
            let code = errno
            guard code == ENOENT || code == ENOTDIR else {
                return (nil, missing, "Source path could not be inspected: \(String(cString: strerror(code))).")
            }
            if let item = try? DerivedDataFileSystem.identity(at: cursor), item.isSymbolicLink {
                return (nil, missing, "Source has an unresolved symbolic link.")
            }
            missing = true
            guard cursor.path != "/" else { return (nil, true, "Source filesystem is unavailable.") }
            cursor.deleteLastPathComponent()
        }
    }

    private func validateRoot(_ root: URL) throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let forbidden = [
            "/", "/Users", "/Volumes", "/Applications", "/System", "/Library", "/private", "/private/tmp",
            "/private/var",
        ]
        let homeFolders = [
            "", "Library", "Library/Developer", "Library/Developer/Xcode", "Documents", "Desktop", "Downloads",
        ]
        let volume = try? root.resourceValues(forKeys: [.volumeURLKey]).volume
        guard !forbidden.contains(root.path),
            !(root.pathComponents.starts(with: ["/", "Users"]) && root.pathComponents.count <= 3),
            !homeFolders.contains(where: { root == home.appendingPathComponent($0).standardizedFileURL }),
            volume?.resolvingSymlinksInPath() != root,
            root.pathComponents.count >= 3
        else {
            throw DerivedDataError("Unsafe Derived Data location: \(root.path)")
        }
        let git = try? command(root, ["rev-parse", "--show-toplevel"])
        if let git, git.succeeded,
            URL(fileURLWithPath: Self.outputPath(git.standardOutput)).resolvingSymlinksInPath() == root
        {
            throw DerivedDataError("A source checkout cannot be used as the Derived Data cleanup root.")
        }
    }

    private func hasGitMarker(above directory: URL) -> Bool {
        var cursor = directory
        while true {
            do {
                if try DerivedDataFileSystem.identity(at: cursor.appendingPathComponent(".git")) != nil { return true }
            } catch {
                return true
            }
            if cursor.path == "/" { return false }
            cursor.deleteLastPathComponent()
        }
    }

    private static func contains(_ parent: URL, _ child: URL) -> Bool {
        let lhs = parent.standardizedFileURL.pathComponents
        return child.standardizedFileURL.pathComponents.starts(with: lhs)
    }

    private static func canonical(_ url: URL) -> URL {
        var cursor = url.standardizedFileURL
        var suffix: [String] = []
        while cursor.path != "/" {
            var info = stat()
            if lstat(cursor.path, &info) == 0 { break }
            guard errno == ENOENT || errno == ENOTDIR else { break }
            suffix.insert(cursor.lastPathComponent, at: 0)
            cursor.deleteLastPathComponent()
        }
        return suffix.reduce(cursor.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
    }

    private static func outputPath(_ output: String) -> String {
        output.hasSuffix("\n") ? String(output.dropLast()) : output
    }

    /// Reads Xcode's configured Derived Data location, falling back to the default path.
    static func resolvedLocation() -> URL {
        let fallback = defaultLocation()
        guard
            let result = try? Shell.run(
                "/usr/bin/defaults",
                ["read", "com.apple.dt.Xcode", "IDECustomDerivedDataLocation"]),
            result.succeeded
        else {
            return fallback
        }

        return sanitizedLocation(forRawValue: result.standardOutput, fallback: fallback)
    }

    static func defaultLocation() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
    }

    static func sanitizedLocation(forRawValue rawValue: String, fallback: URL) -> URL {
        let raw = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return fallback }
        let expanded = (raw as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return fallback }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL
        guard standardized.path != "/", standardized.pathComponents.count >= 3 else {
            return fallback
        }
        return URL(fileURLWithPath: standardized.path, isDirectory: true)
    }
}

struct DerivedDataError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Descriptor-relative traversal never follows a link into a source tree or another volume.
enum DerivedDataFileSystem {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int
        let kind: mode_t

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            birthSeconds = value.st_birthtimespec.tv_sec
            birthNanoseconds = value.st_birthtimespec.tv_nsec
            kind = value.st_mode & S_IFMT
        }

        var isDirectory: Bool { kind == S_IFDIR }
        var isRegularFile: Bool { kind == S_IFREG }
        var isSymbolicLink: Bool { kind == S_IFLNK }
    }

    static func identity(at url: URL) throws -> Identity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw failure(url.path)
        }
        return Identity(info)
    }

    static func identity(_ descriptor: Int32) throws -> Identity {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure("Inspect directory") }
        return Identity(info)
    }

    static func openDirectory(_ url: URL) throws -> Int32 {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(url.path) }
        return descriptor
    }

    static func names(in descriptor: Int32) throws -> [String] {
        let copy = dup(descriptor)
        guard copy >= 0 else { throw failure("Read directory") }
        guard let directory = fdopendir(copy) else {
            close(copy)
            throw failure("Read directory")
        }
        defer { closedir(directory) }
        rewinddir(directory)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw failure("Read directory") }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }

    static func measure(parent: Int32, name: String, device: dev_t) throws -> Int64 {
        try Task.checkCancellation()
        let info = try inspect(parent: parent, name: name, device: device)
        let identity = Identity(info)
        if identity.isSymbolicLink { return 0 }
        if !identity.isDirectory { return identity.isRegularFile ? Int64(info.st_blocks) * 512 : 0 }
        let descriptor = try openChild(parent: parent, name: name, expected: identity)
        defer { close(descriptor) }
        return try names(in: descriptor).reduce(Int64(0)) {
            $0 + (try measure(parent: descriptor, name: $1, device: device))
        }
    }

    static func remove(parent: Int32, name: String, expected: Identity) throws {
        guard name != ".", name != "..", !name.contains("/"), !name.isEmpty else {
            throw DerivedDataError("Invalid top-level entry.")
        }
        let rootDevice = try identity(parent).device
        guard Identity(try inspect(parent: parent, name: name, device: rootDevice)) == expected else {
            throw DerivedDataError("Entry changed since review.")
        }
        // Preflight mount boundaries before removing any contents of this item.
        _ = try measure(parent: parent, name: name, device: rootDevice)
        try removeTree(parent: parent, name: name, expected: expected, device: rootDevice)
    }

    private static func removeTree(parent: Int32, name: String, expected: Identity, device: dev_t) throws {
        guard Identity(try inspect(parent: parent, name: name, device: device)) == expected else {
            throw DerivedDataError("Entry changed during removal.")
        }
        if expected.isDirectory {
            let descriptor = try openChild(parent: parent, name: name, expected: expected)
            defer { close(descriptor) }
            for child in try names(in: descriptor) {
                let identity = Identity(try inspect(parent: descriptor, name: child, device: device))
                try removeTree(parent: descriptor, name: child, expected: identity, device: device)
            }
        }
        guard Identity(try inspect(parent: parent, name: name, device: device)) == expected else {
            throw DerivedDataError("Entry replaced during removal.")
        }
        guard unlinkat(parent, name, expected.isDirectory ? AT_REMOVEDIR : 0) == 0 else {
            throw failure(name)
        }
    }

    private static func inspect(parent: Int32, name: String, device: dev_t) throws -> stat {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure(name) }
        guard info.st_dev == device else {
            throw DerivedDataError("Refusing to cross a mounted filesystem: \(name)")
        }
        return info
    }

    private static func openChild(parent: Int32, name: String, expected: Identity) throws -> Int32 {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(name) }
        do {
            guard try identity(descriptor) == expected else {
                throw DerivedDataError("Directory changed while opening: \(name)")
            }
        } catch {
            close(descriptor)
            throw error
        }
        return descriptor
    }

    private static func failure(_ operation: String) -> DerivedDataError {
        DerivedDataError("\(operation): \(String(cString: strerror(errno)))")
    }
}
