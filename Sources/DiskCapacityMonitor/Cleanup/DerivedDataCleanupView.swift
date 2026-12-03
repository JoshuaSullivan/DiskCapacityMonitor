import SwiftUI

@MainActor
final class DerivedDataCleanupViewModel: ObservableObject {
    enum Phase { case scanning, ready, confirming, deleting, stopping, finished, failed }

    struct Approval {
        let snapshot: DerivedDataSnapshot
        let selection: Set<String>
        let mode: DerivedDataMode
    }

    @Published private(set) var phase: Phase = .scanning
    @Published private(set) var mode: DerivedDataMode = .smart
    @Published private(set) var snapshot: DerivedDataSnapshot?
    @Published private(set) var selection: Set<String> = []
    @Published private(set) var progress = DerivedDataProgress(processed: 0, total: 0, currentItem: nil)
    @Published private(set) var report: DerivedDataReport?
    @Published private(set) var error: String?

    var onFinished: (() -> Void)?
    private let location: URL?
    private let service: DerivedDataCleanup
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    private var stopFlag = DerivedDataStopFlag()

    init(location: URL? = nil, service: DerivedDataCleanup = DerivedDataCleanup()) {
        self.location = location
        self.service = service
    }

    var isDeleting: Bool { phase == .deleting || phase == .stopping }
    var canClose: Bool { !isDeleting && phase != .confirming }
    var candidates: [DerivedDataEntry] {
        (snapshot?.entries ?? []).filter { mode == .total || $0.classification != .protected }
    }
    var protectedCount: Int {
        (snapshot?.entries ?? []).filter { $0.classification == .protected }.count
    }
    var selectedBytes: Int64 {
        candidates.filter { selection.contains($0.id) }.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
    }

    @discardableResult
    func load() -> Task<Void, Never>? {
        guard !isDeleting, phase != .confirming else { return nil }
        operation?.cancel()
        generation = UUID()
        let token = generation
        let service = service
        let location = location
        phase = .scanning
        snapshot = nil
        selection = []
        report = nil
        error = nil
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try service.scan(at: location ?? DerivedDataCleanup.resolvedLocation()) }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                switch result {
                case .success(let snapshot):
                    self.snapshot = snapshot
                    self.phase = .ready
                    self.applyDefaults()
                case .failure(let error):
                    self.error = error.localizedDescription
                    self.phase = .failed
                }
            }
        }
        operation = task
        return task
    }

    func setMode(_ mode: DerivedDataMode) {
        guard phase == .ready else { return }
        self.mode = mode
        applyDefaults()
    }

    private func applyDefaults() {
        selection =
            mode == .smart
            ? Set(candidates.filter { $0.classification == .stale }.map(\.id)) : []
    }

    func setSelected(_ id: String, _ selected: Bool) {
        guard phase == .ready, candidates.contains(where: { $0.id == id }) else { return }
        if selected { selection.insert(id) } else { selection.remove(id) }
    }

    func selectAll() {
        guard phase == .ready else { return }
        selection = Set(candidates.map(\.id))
    }

    func deselectAll() {
        guard phase == .ready else { return }
        selection = []
    }

    func prepareApproval() -> Approval? {
        guard phase == .ready, let snapshot, !selection.isEmpty else { return nil }
        phase = .confirming
        return Approval(snapshot: snapshot, selection: selection, mode: mode)
    }

    func cancelApproval() {
        guard phase == .confirming else { return }
        phase = .ready
    }

    @discardableResult
    func clean(_ approval: Approval) -> Task<Void, Never>? {
        guard phase == .confirming else { return nil }
        phase = .deleting
        let flag = DerivedDataStopFlag()
        stopFlag = flag
        progress = DerivedDataProgress(processed: 0, total: approval.selection.count, currentItem: nil)
        let service = service
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let report = await service.clean(
                approval.snapshot, selection: approval.selection, mode: approval.mode,
                shouldStop: { flag.isSet },
                progress: { update in
                    await MainActor.run { [weak self] in
                        self?.progress = update
                    }
                }
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.report = report
                self.phase = .finished
                self.onFinished?()
            }
        }
        operation = task
        return task
    }

    func stop() {
        guard phase == .deleting else { return }
        stopFlag.set()
        phase = .stopping
    }

    func close() {
        guard canClose else { return }
        generation = UUID()
        operation?.cancel()
    }
}

private final class DerivedDataStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

struct DerivedDataCleanupView: View {
    @ObservedObject var model: DerivedDataCleanupViewModel
    let confirm: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Derived Data Cleanup").font(.headline)
                Spacer()
                Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(DerivedDataMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
                .disabled(model.phase != .ready)
                .accessibilityIdentifier("DerivedDataMode")
            }
            if let snapshot = model.snapshot {
                Text(snapshot.location.path).font(.caption).textSelection(.enabled)
            }
            Text(
                model.mode == .smart
                    ? "Smart preserves mapped live checkouts/worktrees. Unknown ownership and shared caches require your selection."
                    : "Total can remove active project build data and shared caches. Select only what you want to purge."
            )
            .foregroundStyle(.secondary)
            Text("Quit Xcode and stop builds before deleting. Other Derived Data locations are not searched.")
                .font(.caption)
                .foregroundStyle(.secondary)
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if model.phase == .ready {
                    Text("\(model.selection.count) selected; approximately \(size(model.selectedBytes))")
                        .font(.caption)
                }
                Spacer()
                if model.isDeleting {
                    Button(model.phase == .stopping ? "Stopping After Current Item..." : "Stop After Current Item") {
                        model.stop()
                    }
                    .disabled(model.phase == .stopping)
                    .accessibilityIdentifier("DerivedDataStop")
                } else {
                    Button("Close", action: close).keyboardShortcut(.cancelAction)
                        .disabled(!model.canClose)
                    if model.phase == .finished || model.phase == .failed {
                        Button("Scan Again") { model.load() }
                    } else {
                        Button("Purge Selected...", action: confirm)
                            .keyboardShortcut(.defaultAction)
                            .disabled(model.phase != .ready || model.selection.isEmpty)
                            .accessibilityIdentifier("DerivedDataConfirm")
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 760, height: 580)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .scanning:
            ProgressView("Mapping checkouts and measuring Derived Data...")
        case .deleting, .stopping:
            VStack(spacing: 12) {
                ProgressView(value: Double(model.progress.processed), total: Double(max(1, model.progress.total)))
                Text("\(model.progress.processed) of \(model.progress.total) top-level items processed")
                if let name = model.progress.currentItem {
                    Text("Removing \(name)").lineLimit(2)
                }
                Text("Each top-level item is one step, regardless of its contents.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .failed:
            Text(model.error ?? "Could not scan Derived Data.").foregroundStyle(.red)
        case .finished:
            if let report = model.report {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(report.summary).font(.headline)
                        Text(
                            "Successfully removed items contained approximately \(size(report.estimatedBytesRemoved)) of known allocated data. Actual free-space gains may differ."
                        )
                        ForEach(Array(report.outcomes.enumerated()), id: \.offset) { _, outcome in
                            Text(
                                "\(String(describing: outcome.status).capitalized): \(outcome.name)\(outcome.message.isEmpty ? "" : " - " + outcome.message)"
                            )
                            .foregroundStyle(outcome.status == .failed ? Color.red : Color.primary)
                            .textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .ready, .confirming:
            review
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if model.mode == .smart {
                    Text("\(model.protectedCount) mapped live-checkout items protected").font(.caption)
                }
                Spacer()
                Button("All") { model.selectAll() }.buttonStyle(.link)
                Button("None") { model.deselectAll() }.buttonStyle(.link)
            }.disabled(model.phase != .ready)
            if model.snapshot?.identity == nil {
                Text("No Derived Data found at this location.").foregroundStyle(.secondary)
            } else if model.candidates.isEmpty {
                Text(model.protectedCount > 0 ? "All items are protected by live checkouts." : "Derived Data is empty.")
                    .foregroundStyle(.secondary)
            } else {
                List(model.candidates) { entry in
                    Toggle(
                        isOn: Binding(
                            get: { model.selection.contains(entry.id) },
                            set: { model.setSelected(entry.id, $0) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.id).font(.headline)
                                Spacer()
                                Text(entry.sizeBytes.map { "~" + size($0) } ?? "Size unknown")
                                    .monospacedDigit()
                            }
                            Text("\(entry.classification.rawValue): \(entry.reason)")
                                .font(.caption).foregroundStyle(.secondary)
                            if let workspace = entry.workspace {
                                Text(workspace.path).font(.caption).textSelection(.enabled)
                            }
                        }.padding(.vertical, 4)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(model.phase != .ready)
                }
            }
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteSizeFormatter.string(fromBytes: bytes, binary: UserSettings.shared.useBinaryUnits)
    }
}
