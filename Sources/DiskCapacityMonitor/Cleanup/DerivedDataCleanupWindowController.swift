import AppKit
import SwiftUI

@MainActor
final class DerivedDataCleanupWindowController: NSObject, NSWindowDelegate {
    private let model: DerivedDataCleanupViewModel
    private let onClose: () -> Void
    private var window: NSWindow?
    private var didClose = false

    init(
        model: DerivedDataCleanupViewModel? = nil,
        onFinished: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.model = model ?? DerivedDataCleanupViewModel()
        self.onClose = onClose
        super.init()
        self.model.onFinished = onFinished
    }

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let view = DerivedDataCleanupView(
            model: model,
            confirm: { [weak self] in self?.confirm() },
            close: { [weak self] in self?.window?.performClose(nil) }
        )
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Derived Data Cleanup"
        window.identifier = NSUserInterfaceItemIdentifier("DerivedDataCleanupWindow")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        model.load()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { model.canClose }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        model.close()
        onClose()
    }

    private func confirm() {
        guard let approval = model.prepareApproval() else { return }
        let bytes = ByteSizeFormatter.string(fromBytes: model.selectedBytes, binary: UserSettings.shared.useBinaryUnits)
        let alert = NSAlert()
        alert.messageText = "Permanently purge \(approval.selection.count) selected item(s)?"
        alert.informativeText = """
            \(approval.snapshot.location.path)

            Approximately \(bytes) of known allocated data is selected. Unknown sizes are not included.
            \(approval.mode == .total ? "Total cleanup may remove active checkout build data and shared caches." : "Smart cleanup rechecks checkout protection before deletion.")

            Quit Xcode and stop all builds first. This cannot be undone. Xcode will rebuild deleted data when needed.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Purge")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            model.cancelApproval()
            return
        }
        model.clean(approval)
    }
}
