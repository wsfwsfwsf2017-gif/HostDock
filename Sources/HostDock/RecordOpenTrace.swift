import AppKit
import SwiftUI

// Each presentation owns its anchor; two popovers can overlap while the first animates out.
struct RecordPopoverAnchor: NSViewRepresentable {
    @MainActor final class Source {
        weak var view: NSView?
        var opening: RecordOpenTrace?
    }
    let source: Source
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        source.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

@MainActor
final class RecordOpenTrace: NSObject {
    let id = UUID()
    let recordID: UUID
    private var completion: ((Bool) -> Void)?
    private let diagnostics: DiagnosticLog
    private weak var window: NSWindow?
    private var seen: Set<DiagnosticEvent> = []

    init(recordID: UUID, window: NSWindow?, diagnostics: DiagnosticLog) {
        self.recordID = recordID
        self.window = window
        self.diagnostics = diagnostics
        super.init()
        if window != nil {
            NotificationCenter.default.addObserver(self, selector: #selector(willClose(_:)),
                                                   name: NSPopover.willCloseNotification, object: nil)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        diagnostics.retireAlias(id)
    }

    func afterClose(_ action: @escaping (Bool) -> Void) {
        mark(.recordWaitingForPopoverClose)
        completion = action
        // Some presentation styles don't send NSPopover notifications. Never open
        // over a visible window or leave subsequent clicks permanently blocked.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.completion != nil else { return }
            self.complete(closed: self.seen.contains(.popoverDisappeared) && self.window?.isVisible != true)
        }
    }

    func disappeared() {
        mark(.popoverDisappeared)
        if !seen.contains(.popoverWillClose), window?.isVisible != true { complete(closed: true) }
    }

    private func complete(closed: Bool) {
        guard let action = completion else { return }
        completion = nil
        // Leave the AppKit close callback before SwiftUI changes the workspace.
        DispatchQueue.main.async { action(closed) }
    }

    @objc private func willClose(_ notification: Notification) {
        guard let window, let popover = notification.object as? NSPopover,
              popover.contentViewController?.viewIfLoaded?.window === window else { return }
        NotificationCenter.default.removeObserver(self, name: NSPopover.willCloseNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didClose(_:)),
                                               name: NSPopover.didCloseNotification, object: popover)
        mark(.popoverWillClose)
    }

    @objc private func didClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSPopover.didCloseNotification, object: notification.object)
        mark(.popoverDidClose)
        complete(closed: true)
    }

    // Observing a SwiftUI body must not publish a change or log subsequent layout passes.
    func mark(_ event: DiagnosticEvent, focusWindow: DiagnosticFocusWindow? = nil, focusAccepted: Bool? = nil) {
        guard seen.insert(event).inserted else { return }
        diagnostics.record(event, id: recordID, relatedID: id, popoverVisible: window?.isVisible,
                           focusWindow: focusWindow, focusAccepted: focusAccepted, critical: true)
    }

    func focusTarget(_ target: NSWindow?) -> DiagnosticFocusWindow {
        guard let target else { return .noKeyWindow }
        if target === window { return .sourcePopover }
        return target.isMainWindow ? .mainWindow : .otherWindow
    }
}
