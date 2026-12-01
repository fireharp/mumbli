import Cocoa
import ApplicationServices
import CoreGraphics

/// Sends one paste shortcut for each dictation.
@MainActor
final class TextInjector {
    private let log = FileLogger.shared
    private var queuedInsertion: Task<InjectionResult, Never>?
    private var previousPasteObservation: Task<Void, Never>?

    enum InjectionResult {
        case clipboardPaste
        case failed(String)
    }

    struct CapturedTarget {
        let app: NSRunningApplication
        let element: AXUIElement?

        var description: String {
            "CapturedTarget(app=\(app.bundleIdentifier ?? "nil"), pid=\(app.processIdentifier))"
        }
    }

    /// Capture the target app before transcription and polishing.
    static func captureFocusedTarget() -> CapturedTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return CapturedTarget(app: app, element: focusedElement(in: app))
    }

    @discardableResult
    func inject(text: String, target: CapturedTarget?) async -> InjectionResult {
        let target = target ?? Self.captureFocusedTarget()
        let precedingInsertion = queuedInsertion
        let insertion = Task {
            _ = await precedingInsertion?.value
            await previousPasteObservation?.value
            return await insertOnce(text, into: target)
        }
        queuedInsertion = insertion
        return await insertion.value
    }

    private func insertOnce(_ text: String, into target: CapturedTarget?) async -> InjectionResult {
        guard let target, !target.app.isTerminated else {
            return .failed("The target app is no longer available")
        }
        let app = target.app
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
        let focusedElement = Self.focusedElement(in: app)
        if let element = target.element, let focusedElement, !CFEqual(element, focusedElement) {
            return .failed("The focused field changed before the paste")
        }

        let pasteboard = NSPasteboard.general
        let initialCount = pasteboard.changeCount
        let expectedEdit = focusedElement.flatMap { ExpectedEdit(element: $0, inserting: text) }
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

        // Give the receiver time to read before a queued paste replaces this text.
        // Some editors provide no useful readback, so the wait must be bounded.
        let deadline = ContinuousClock.now + .seconds(1)
        previousPasteObservation = Task {
            while ContinuousClock.now < deadline, pasteboard.changeCount == clearedCount,
                  expectedEdit?.isVisible != true, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        return .clipboardPaste
    }

    private static func focusedElement(in app: NSRunningApplication) -> AXUIElement? {
        let application = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// Recognize an exact edit before reusing a clipboard that still holds an earlier paste.
    private struct ExpectedEdit {
        let element: AXUIElement
        let valueAfterPaste: String

        init?(element: AXUIElement, inserting text: String) {
            guard let value = Self.textValue(of: element) else { return nil }
            let original = value as NSString
            var selection: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selection) == .success,
                  let selection, CFGetTypeID(selection) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            guard AXValueGetValue(selection as! AXValue, .cfRange, &range),
                  range.location >= 0, range.location <= original.length,
                  range.length >= 0, range.length <= original.length - range.location else { return nil }
            let updated = original.replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
            guard updated != value else { return nil }
            self.element = element
            self.valueAfterPaste = updated
        }

        var isVisible: Bool { Self.textValue(of: element) == valueAfterPaste }

        private static func textValue(of element: AXUIElement) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
            return value as? String
        }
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
