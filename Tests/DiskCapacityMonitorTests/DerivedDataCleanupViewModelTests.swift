import AppKit
import XCTest

@testable import DiskCapacityMonitor

@MainActor
final class DerivedDataCleanupViewModelTests: XCTestCase {
    private var root: URL!
    private var data: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("dcm-derived-data-ui-\(UUID())")
            .resolvingSymlinksInPath()
        data = root.appendingPathComponent("DerivedData")
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    private var noGit: DerivedDataCleanup.Command {
        { _, _ in ShellResult(exitCode: 128, standardOutput: "", standardError: "not a git repository") }
    }

    private func fixture(_ name: String, workspace: URL? = nil) throws {
        let url = data.appendingPathComponent(name)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        if let workspace {
            try PropertyListSerialization.data(
                fromPropertyList: ["WorkspacePath": workspace.path], format: .xml, options: 0
            ).write(to: url.appendingPathComponent("info.plist"))
        }
    }

    func testDefaultsModesAndProtectedSelection() async throws {
        let repository = root.appendingPathComponent("repo")
        try fm.createDirectory(at: repository, withIntermediateDirectories: true)
        let result = try GitCleanupService.execute(in: repository, arguments: ["init", "--initial-branch=main"])
        XCTAssertTrue(result.succeeded, result.standardError)
        try fixture("protected", workspace: repository)
        try fixture("stale", workspace: root.appendingPathComponent("missing"))
        try fixture("ambiguous")
        let model = DerivedDataCleanupViewModel(location: data)

        await model.load()?.value

        XCTAssertEqual(model.mode, .smart)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.selection, ["stale"])
        XCTAssertEqual(model.protectedCount, 1)
        model.setSelected("protected", true)
        XCTAssertEqual(model.selection, ["stale"])
        model.selectAll()
        XCTAssertEqual(model.selection, ["stale", "ambiguous"])
        model.setMode(.total)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(model.candidates.count, 3)
        model.selectAll()
        XCTAssertEqual(model.selection.count, 3)
        model.deselectAll()
        XCTAssertNil(model.prepareApproval())
        model.setMode(.smart)
        XCTAssertEqual(model.selection, ["stale"])
    }

    func testConfirmationFreezesSelectionAndCancelDeletesNothing() async throws {
        try fixture("a", workspace: root.appendingPathComponent("missing-a"))
        try fixture("b", workspace: root.appendingPathComponent("missing-b"))
        let model = DerivedDataCleanupViewModel(location: data, service: DerivedDataCleanup(command: noGit))
        await model.load()?.value
        model.setSelected("b", false)

        let approval = try XCTUnwrap(model.prepareApproval())
        model.setMode(.total)
        model.setSelected("b", true)
        model.selectAll()

        XCTAssertEqual(model.phase, .confirming)
        XCTAssertFalse(model.canClose)
        XCTAssertEqual(approval.selection, ["a"])
        XCTAssertEqual(approval.mode, .smart)
        XCTAssertEqual(model.selection, ["a"])
        model.cancelApproval()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(fm.fileExists(atPath: data.appendingPathComponent("a").path))
        model.close()
        XCTAssertTrue(fm.fileExists(atPath: data.appendingPathComponent("b").path))
    }

    func testStopKeepsWindowOwnedUntilCurrentItemFinishesAndReportsResults() async throws {
        try fixture("a", workspace: root.appendingPathComponent("missing-a"))
        try fixture("b", workspace: root.appendingPathComponent("missing-b"))
        let entered = expectation(description: "Removal entered")
        let resume = DispatchSemaphore(value: 0)
        let service = DerivedDataCleanup(command: noGit) { parent, name, identity in
            entered.fulfill()
            _ = resume.wait(timeout: .now() + 10)
            try DerivedDataFileSystem.remove(parent: parent, name: name, expected: identity)
        }
        let model = DerivedDataCleanupViewModel(location: data, service: service)
        var completions = 0
        model.onFinished = { completions += 1 }
        await model.load()?.value
        let approval = try XCTUnwrap(model.prepareApproval())
        let task = try XCTUnwrap(model.clean(approval))
        await fulfillment(of: [entered], timeout: 10)

        XCTAssertFalse(model.canClose)
        XCTAssertNil(model.load())
        model.close()
        model.stop()
        XCTAssertEqual(model.phase, .stopping)
        resume.signal()
        await task.value

        XCTAssertEqual(model.phase, .finished)
        XCTAssertTrue(model.canClose)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.report?.count(.deleted), 1)
        XCTAssertEqual(model.report?.notStarted, 1)
        XCTAssertEqual(model.progress.processed, 1)
        XCTAssertEqual(model.progress.total, 2)
    }

    func testClosedOrSupersededScanCannotPublishLateResults() async throws {
        try fixture("a")
        let entered = expectation(description: "First scan entered")
        let resume = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var blocked = false
        let command: DerivedDataCleanup.Command = { _, _ in
            lock.lock()
            let shouldBlock = !blocked
            blocked = true
            lock.unlock()
            if shouldBlock {
                entered.fulfill()
                _ = resume.wait(timeout: .now() + 10)
            }
            return ShellResult(exitCode: 128, standardOutput: "", standardError: "not a git repository")
        }
        let model = DerivedDataCleanupViewModel(location: data, service: DerivedDataCleanup(command: command))
        let oldTask = try XCTUnwrap(model.load())
        await fulfillment(of: [entered], timeout: 10)
        let newTask = try XCTUnwrap(model.load())
        await newTask.value
        XCTAssertEqual(model.phase, .ready)
        model.close()
        resume.signal()
        await oldTask.value
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.snapshot?.entries.count, 1)
    }

    func testFatalScanFailureAndMissingRootAreDistinct() async throws {
        let unsafe = DerivedDataCleanupViewModel(
            location: fm.homeDirectoryForCurrentUser, service: DerivedDataCleanup(command: noGit)
        )
        await unsafe.load()?.value
        XCTAssertEqual(unsafe.phase, .failed)
        XCTAssertNotNil(unsafe.error)
        XCTAssertNil(unsafe.prepareApproval())

        let missing = DerivedDataCleanupViewModel(
            location: root.appendingPathComponent("absent"), service: DerivedDataCleanup(command: noGit)
        )
        await missing.load()?.value
        XCTAssertEqual(missing.phase, .ready)
        XCTAssertNil(missing.snapshot?.identity)
        XCTAssertTrue(missing.selection.isEmpty)
    }

    func testWindowReopeningReusesHostAndCloseCompletesOnce() async throws {
        _ = NSApplication.shared
        try fixture("ambiguous")
        let model = DerivedDataCleanupViewModel(location: data, service: DerivedDataCleanup(command: noGit))
        var closes = 0
        let controller = DerivedDataCleanupWindowController(
            model: model, onFinished: {}, onClose: { closes += 1 }
        )
        controller.show()
        let window = try XCTUnwrap(
            NSApp.windows.first {
                $0.identifier?.rawValue == "DerivedDataCleanupWindow"
            })
        defer { window.close() }
        controller.show()
        XCTAssertEqual(
            NSApp.windows.filter {
                $0.identifier?.rawValue == "DerivedDataCleanupWindow"
            }.count, 1)
        XCTAssertNotNil(window.contentViewController)
        window.performClose(nil)
        XCTAssertEqual(closes, 1)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        XCTAssertEqual(closes, 1)
    }
}
