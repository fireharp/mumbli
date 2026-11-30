import Cocoa
import CoreGraphics

/// Delivers each dictation with one paste into the target app's focused field.
@MainActor
final class TextInjector {
    private let log = FileLogger.shared
    private var queuedPaste: Task<InjectionResult, Never>?

    enum InjectionResult {
        case clipboardPaste
        case failed(String)
    }

    struct CapturedTarget {
        let app: NSRunningApplication

        var description: String {
            "CapturedTarget(app=\(app.bundleIdentifier ?? "nil"), pid=\(app.processIdentifier))"
        }
    }

    /// Capture the target app before transcription and polishing.
    static func captureFocusedTarget() -> CapturedTarget? {
        NSWorkspace.shared.frontmostApplication.map { CapturedTarget(app: $0) }
    }

    @discardableResult
    func inject(text: String, target: CapturedTarget?) async -> InjectionResult {
        let app = target?.app ?? NSWorkspace.shared.frontmostApplication
        let precedingPaste = queuedPaste
        let paste = Task {
            _ = await precedingPaste?.value
            return await pasteOnce(text, into: app)
        }
        queuedPaste = paste
        return await paste.value
    }

    private func pasteOnce(_ text: String, into app: NSRunningApplication?) async -> InjectionResult {
        guard let app, !app.isTerminated else {
            return .failed("The target app is no longer available")
        }
        guard CGPreflightPostEventAccess() else {
            return .failed("Accessibility access is required to paste")
        }

        let source = CGEventSource(stateID: .hidSystemState)
        // The virtual key code for V is 9.
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            return .failed("Could not create the paste shortcut")
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        if !app.isActive {
            app.activate(options: [.activateIgnoringOtherApps])
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard app.isActive else {
            return .failed("Could not activate the target app")
        }

        let pasteboard = NSPasteboard.general
        let initialCount = pasteboard.changeCount
        guard let previousItems = clipboardSnapshot(pasteboard) else {
            return .failed("Could not preserve the clipboard contents")
        }
        guard pasteboard.changeCount == initialCount else {
            return .failed("The clipboard changed during paste setup")
        }

        let clearedCount = pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            if pasteboard.changeCount == clearedCount && !previousItems.isEmpty {
                pasteboard.writeObjects(previousItems)
            }
            return .failed("Could not write the dictation to the clipboard")
        }

        guard pasteboard.changeCount == clearedCount else {
            return .failed("The clipboard changed during paste setup")
        }
        keyDown.postToPid(app.processIdentifier)
        keyUp.postToPid(app.processIdentifier)
        log.log("[TextInjector] Posted Cmd+V to \(app.bundleIdentifier ?? "unknown")")

        // Quartz provides no paste completion signal. Keep the payload available
        // during the grace period before restoring or starting the next paste.
        try? await Task.sleep(for: .milliseconds(300))
        if pasteboard.changeCount == clearedCount {
            pasteboard.clearContents()
            if !previousItems.isEmpty {
                pasteboard.writeObjects(previousItems)
            }
        }
        return .clipboardPaste
    }

    private func clipboardSnapshot(_ pasteboard: NSPasteboard) -> [NSPasteboardItem]? {
        guard let items = pasteboard.pasteboardItems else { return nil }
        var snapshot: [NSPasteboardItem] = []
        for item in items {
            let types = item.types
            guard !types.isEmpty else { return nil }
            let copy = NSPasteboardItem()
            for type in types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else { return nil }
            }
            snapshot.append(copy)
        }
        return snapshot
    }
}
