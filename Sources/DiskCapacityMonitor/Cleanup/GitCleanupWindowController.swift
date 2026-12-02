import AppKit
import Combine
import SwiftUI

/// Presents a repository preview and one confirmation for local Git cleanup.
@MainActor
final class GitCleanupWindowController: NSObject, NSWindowDelegate {
    private let model = GitCleanupViewModel()
    private let onComplete: () -> Void
    private var window: NSWindow?
    private var operation: AnyCancellable?
    private var didComplete = false

    init(onComplete: @escaping () -> Void) {
        self.onComplete = onComplete
        super.init()
    }

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let view = GitCleanupView(
            model: model,
            choose: { [weak self] in self?.chooseRepositories() },
            clean: { [weak self] in self?.confirmCleanup() },
            close: { [weak self] in self?.window?.performClose(nil) }
        )
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Git cleanup"
        window.identifier = NSUserInterfaceItemIdentifier("GitCleanupWindow")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        model.phase != .cleaning
    }

    func windowWillClose(_ notification: Notification) {
        guard !didComplete else { return }
        didComplete = true
        operation?.cancel()
        onComplete()
    }

    private func chooseRepositories() {
        let panel = NSOpenPanel()
        panel.title = "Choose Git repositories"
        panel.message = "Choose checkout folders, not their parent directory. Linked worktrees sharing a Git store are cleaned once."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Scan"
        guard panel.runModal() == .OK else { return }
        operation = model.scan(panel.urls)
    }

    private func confirmCleanup() {
        let selected = model.repositories.filter { model.selection.contains($0.id) }
        guard !selected.isEmpty, model.phase == .ready else { return }
        let count = model.removeMergedBranches ? selected.reduce(0) { $0 + $1.branches.count } : 0
        let alert = NSAlert()
        alert.messageText = "Run Git cleanup?"
        alert.informativeText = """
        Clean \(selected.count) Git store(s) and remove up to \(count) fully merged local branch(es).

        Only LFS objects verified on origin may be pruned. \(model.runMaintenance ? "Normal Git maintenance will also run when enough temporary space is available." : "Git repacking is disabled.")

        Remote branches, tags, existing worktrees, unmerged branches, and working files are preserved. Squash/rebase PR merges are not inferred.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clean Up")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        operation = model.clean(selected)
    }
}

/// Supplies background preview and cleanup operations whose lifetime is owned by the window.
@MainActor
final class GitCleanupViewModel: ObservableObject {
    enum Phase {
        case idle, scanning, ready, cleaning, finished
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var repositories: [GitCleanupRepository] = []
    @Published private(set) var error: String?
    @Published private(set) var result: CleanupResult?
    @Published var selection: Set<String> = []
    @Published var removeMergedBranches = true
    @Published var runMaintenance = true

    func scan(_ directories: [URL]) -> AnyCancellable {
        phase = .scanning
        repositories = []
        selection = []
        error = nil
        result = nil
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { try GitCleanupService().inspect(directories) }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch outcome {
                case .success(let repositories):
                    self.repositories = repositories
                    self.selection = Set(repositories.map(\.id))
                case .failure(let error):
                    self.error = error.localizedDescription
                }
                self.phase = .ready
            }
        }
        return AnyCancellable { task.cancel() }
    }

    func clean(_ repositories: [GitCleanupRepository]) -> AnyCancellable {
        phase = .cleaning
        let removeBranches = removeMergedBranches
        let maintenance = runMaintenance
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = GitCleanupService().clean(
                repositories, removeMergedBranches: removeBranches, runMaintenance: maintenance
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.result = result
                self?.phase = .finished
            }
        }
        return AnyCancellable { task.cancel() }
    }
}

private struct GitCleanupView: View {
    @ObservedObject var model: GitCleanupViewModel
    let choose: () -> Void
    let clean: () -> Void
    let close: () -> Void

    private var busy: Bool { model.phase == .scanning || model.phase == .cleaning }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Git cleanup").font(.headline)
                Spacer()
                Button("Choose Repositories…", action: choose)
                    .accessibilityIdentifier("GitCleanupChoose")
                    .disabled(busy)
            }
            Text("Review local branch and LFS cleanup together. No remote branches or worktrees are deleted.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Toggle("Remove the fully merged local branches listed above", isOn: $model.removeMergedBranches)
                .disabled(model.phase != .ready)
            Toggle("Run normal Git maintenance (no aggressive history expiration)", isOn: $model.runMaintenance)
                .disabled(model.phase != .ready)
            HStack {
                Text("Reclaimed space is measured after cleanup.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.phase == .cleaning)
                Button("Clean Up", action: clean)
                    .accessibilityIdentifier("GitCleanupConfirm")
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.phase != .ready || model.selection.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 680, height: 560)
    }

    @ViewBuilder
    private var content: some View {
        if busy {
            VStack(spacing: 12) {
                ProgressView(model.phase == .scanning ? "Scanning Git repositories…" : "Cleaning Git repositories…")
                Text("Remote verification and disk scans can take several minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let result = model.result {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Reclaimed \(ByteSizeFormatter.string(fromBytes: result.bytesReclaimed, binary: UserSettings.shared.useBinaryUnits))")
                        .font(.headline)
                    Text(result.summary).textSelection(.enabled)
                    ForEach(Array(result.errors.enumerated()), id: \.offset) { _, error in
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let error = model.error {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
        } else if model.repositories.isEmpty {
            Text("Choose one or more Git checkout folders to preview cleanup.")
                .foregroundStyle(.secondary)
        } else {
            List(model.repositories) { repository in
                Toggle(isOn: Binding(
                    get: { model.selection.contains(repository.id) },
                    set: { selected in
                        if selected { model.selection.insert(repository.id) }
                        else { model.selection.remove(repository.id) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(repository.directory.path).font(.headline).textSelection(.enabled)
                        if repository.defaultReference == nil {
                            Text("Default remote branch is not known locally; local branches will be kept.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text(repository.branches.isEmpty
                                ? "No fully merged inactive local branches."
                                : "Fully merged local branches: " + repository.branches.map(\.name).joined(separator: ", "))
                        }
                        Text("\(repository.retainedBranchCount) other local branch(es) retained. Squash/rebase PR merges are not inferred.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("LFS preview (additional objects may become eligible after branch removal):")
                            .font(.caption)
                        Text(repository.lfsPreview)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 6)
                }
                .toggleStyle(.checkbox)
            }
        }
    }
}
