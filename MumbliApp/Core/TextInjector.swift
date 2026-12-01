import Cocoa
import ApplicationServices
import CoreGraphics

/// Selects one delivery method for each dictation before editing the target.
@MainActor
final class TextInjector {
    private let log = FileLogger.shared
    private var queuedInsertion: Task<InjectionResult, Never>?
    private var pendingPaste: PendingPaste?

    enum InjectionResult {
        case accessibilityAPI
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
        if let element = target.element {
            var writable = DarwinBoolean(false)
            let attribute = kAXSelectedTextAttribute as CFString
            if AXUIElementIsAttributeSettable(element, attribute, &writable) == .success, writable.boolValue {
                let status = AXUIElementSetAttributeValue(element, attribute, text as CFString)
                guard status == .success else {
                    return .failed("Accessibility insertion could not be confirmed (\(status.rawValue))")
                }
                return .accessibilityAPI
            }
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
        let focusedElement = Self.focusedElement(in: app)
        if let element = target.element, let focusedElement, !CFEqual(element, focusedElement) {
            return .failed("The focused field changed before the paste")
        }

        let pasteboard = NSPasteboard.general
        let initialCount = pasteboard.changeCount
        // A second fallback could replace a transcript before the first app reads it.
        if let pendingPaste, pendingPaste.changeCount == initialCount,
           !pendingPaste.insertionObserved {
            return .failed("Previous paste is unconfirmed. The new dictation is saved in History.")
        }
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
        let paste = PendingPaste(changeCount: clearedCount, expectedEdit: expectedEdit)
        pendingPaste = paste
        keyDown.postToPid(app.processIdentifier)
        keyUp.postToPid(app.processIdentifier)
        log.log("[TextInjector] Posted Cmd+V to \(app.bundleIdentifier ?? "unknown")")

        await observePaste(paste, on: pasteboard)
        return .clipboardPaste
    }

    private func observePaste(_ paste: PendingPaste, on pasteboard: NSPasteboard) async {
        guard paste.expectedEdit != nil else { return }
        let deadline = ContinuousClock.now + .seconds(1)
        repeat {
            if pasteboard.changeCount != paste.changeCount || paste.insertionObserved {
                pendingPaste = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline && !Task.isCancelled
    }

    private static func focusedElement(in app: NSRunningApplication) -> AXUIElement? {
        let application = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private struct PendingPaste {
        let changeCount: Int
        let expectedEdit: ExpectedEdit?

        var insertionObserved: Bool { expectedEdit?.isVisible == true }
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
