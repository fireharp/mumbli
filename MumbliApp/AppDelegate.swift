import Cocoa
import SwiftUI
import AVFoundation

/// App delegate that wires together all core and UI components.
/// Connects: HotkeyManager -> AudioCapture -> STT -> Polish -> TextInjector + HistoryManager
/// Handles first-launch flow, menu bar setup, and UI test launch arguments.
@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    // Core
    private let hotkeyManager = HotkeyManager()
    private let audioCaptureManager = AudioCaptureManager()
    private let textInjector = TextInjector()
    private struct CaptureAttempt {
        let id = UUID()
        let mode: ActivationMode
        let preview: Bool
        let engine: DictationEngine
        let stream: MAIStreamingSession?
        var hasAudio = false
    }
    private var captureAttempt: CaptureAttempt?
    private var latestCaptureID: UUID?

    // Services (direct API)
    private let sttService = ElevenLabsSTTService()
    private let groqSTTService = GroqWhisperSTTService()
    private let maiBatchSTTService = MAIBatchSTTService()
    private let deepgramSTTService = DeepgramSTTService()
    private let polishingService = OpenAIPolishingService()
    private let groqPolishingService = GroqPolishingService()

    // UI
    private let historyManager = HistoryManager()
    private var menuBarController: MenuBarController?
    private let overlayController = OverlayController()
    private var firstLaunchWindow: NSWindow?

    // Test mode flags
    private var isUITesting: Bool {
        CommandLine.arguments.contains("--ui-testing")
    }

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[AppDelegate] applicationDidFinishLaunching")
        // The exact build, so a log excerpt in a bug report identifies it.
        FileLogger.shared.log("[AppDelegate] Mumbli \(AppVersion.full) (\(AppVersion.describe ?? "no git"))")

        if isUITesting {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }

        handleLaunchArguments()
        setupMenuBar()
        NSLog("[AppDelegate] shouldShowFirstLaunch = %d", shouldShowFirstLaunch())

        if shouldShowFirstLaunch() {
            showFirstLaunchFlow()
        } else {
            startApp()
        }

        handleTestSimulations()
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager.stop()
        captureAttempt?.stream?.cancel()
        audioCaptureManager.stopCapture()
    }

    // MARK: - Launch Arguments (UI Testing Support)

    private func handleLaunchArguments() {
        let args = CommandLine.arguments

        if args.contains("--reset-first-launch") {
            UserDefaults.standard.removeObject(forKey: "hasCompletedFirstLaunch")
        }

        if args.contains("--seed-history") {
            seedHistoryForTesting()
        }

        if args.contains("--save-recordings") {
            UserDefaults.standard.set(true, forKey: "debugSaveRecordings")
            NSLog("[AppDelegate] --save-recordings: will save audio to ~/Library/Application Support/Mumbli/recordings/")
        }

        if args.contains("--enable-proof-of-use") {
            ProofOfUseConfig.isEnabled = true
            NSLog("[AppDelegate] --enable-proof-of-use: proof signing enabled")
        }
    }

    private func handleTestSimulations() {
        let args = CommandLine.arguments

        if args.contains("--simulate-dictation") {
            overlayController.show()
        }

        if args.contains("--simulate-dictation-complete") {
            overlayController.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.overlayController.dismiss()
            }
        }

        if args.contains("--simulate-dictation-handsfree") {
            overlayController.show(mode: .handsFree)
        }

        if args.contains("--simulate-dictation-processing") {
            overlayController.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.overlayController.showProcessing()
            }
        }

        if args.contains("--test-fn-hold") {
            NSLog("[AppDelegate] --test-fn-hold: will simulate Fn hold in 3s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.simulateFnHold()
            }
        }

        if args.contains("--test-fn-doubletap") {
            NSLog("[AppDelegate] --test-fn-doubletap: will simulate Fn double-tap in 3s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.simulateFnDoubleTap()
            }
        }

        if args.contains("--test-inject") {
            NSLog("[AppDelegate] --test-inject: will inject test text in 3s (no mic, no API)")
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self = self else { return }
                let target = TextInjector.captureFocusedTarget()
                NSLog("[AppDelegate] --test-inject: captured target = %@", target?.description ?? "nil")
                let result = await self.textInjector.inject(text: "Hello from Mumbli!", target: target)
                NSLog("[AppDelegate] --test-inject: result = %@", "\(result)")
            }
        }

        if args.contains("--test-full") {
            NSLog("[AppDelegate] --test-full: simulating full flow in 3s (no mic, no API)")
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self = self else { return }
                let target = TextInjector.captureFocusedTarget()
                NSLog("[AppDelegate] --test-full: captured target = %@", target?.description ?? "nil")
                self.overlayController.show()
                try? await Task.sleep(for: .seconds(1))
                let testText = "Test dictation text"
                let result = await self.textInjector.inject(text: testText, target: target)
                NSLog("[AppDelegate] --test-full: inject result = %@", "\(result)")
                self.historyManager.addEntry(text: testText)
                NSLog("[AppDelegate] --test-full: saved to history")
                ProofOfUseFacade.shared.recordDictation(.init(
                    engine: "test",
                    mode: "hold",
                    audioDurationSec: 1.0,
                    polished: false
                ))
                NSLog("[AppDelegate] --test-full: proof receipt queued")
                self.overlayController.dismiss(afterDelay: 0.3)
            }
        }

        if args.contains("--preview-overlay") {
            showPreviewWindow(
                title: "Overlay Preview",
                view: ListeningIndicatorView(audioLevelProvider: AudioLevelProvider(), mode: .hold),
                size: NSSize(width: 200, height: 80),
                darkBackground: true
            )
            setupOverlayPreviewHotkeys()
            NSLog("[AppDelegate] --preview-overlay: Fn key wired to overlay show/dismiss")
        }

        if args.contains("--preview-settings") {
            showPreviewWindow(
                title: "Settings Preview",
                view: SettingsView(),
                size: NSSize(width: 460, height: 480),
                darkBackground: false
            )
        }
    }

    // MARK: - Component Preview Windows

    private func showPreviewWindow<V: View>(title: String, view: V, size: NSSize, darkBackground: Bool) {
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable, .resizable]
        window.setContentSize(size)
        if darkBackground {
            window.backgroundColor = .black
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupOverlayPreviewHotkeys() {
        hotkeyManager.onHoldStart = { [weak self] in
            self?.startDictation(mode: .hold, preview: true)
        }
        hotkeyManager.onHoldStop = { [weak self] in
            self?.stopDictation()
        }
        hotkeyManager.onHandsFreeToggle = { [weak self] in
            self?.startDictation(mode: .handsFree, preview: true)
        }
        hotkeyManager.onHandsFreeStop = { [weak self] in
            self?.stopDictation()
        }
    }

    // MARK: - Synthetic Fn Key Simulation

    private func simulateFnHold() {
        hotkeyManager.resetState()
        NSLog("[AppDelegate] simulateFnHold: sending Fn DOWN")
        hotkeyManager.simulateFnState(fnDown: true)

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            NSLog("[AppDelegate] simulateFnHold: sending Fn UP")
            self?.hotkeyManager.simulateFnState(fnDown: false)
        }
    }

    private func simulateFnDoubleTap() {
        hotkeyManager.resetState()
        NSLog("[AppDelegate] simulateFnDoubleTap: sending first tap DOWN")
        hotkeyManager.simulateFnState(fnDown: true)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            NSLog("[AppDelegate] simulateFnDoubleTap: sending first tap UP")
            self?.hotkeyManager.simulateFnState(fnDown: false)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                NSLog("[AppDelegate] simulateFnDoubleTap: sending second tap DOWN")
                self?.hotkeyManager.simulateFnState(fnDown: true)

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    NSLog("[AppDelegate] simulateFnDoubleTap: sending second tap UP")
                    self?.hotkeyManager.simulateFnState(fnDown: false)
                }
            }
        }
    }

    private func seedHistoryForTesting() {
        historyManager.addEntry(text: "This is a test dictation entry for UI testing purposes.")
        historyManager.addEntry(text: "Here is another example of dictated text that was polished by the LLM.")
        historyManager.addEntry(text: "Quick voice note from earlier today.")
    }

    // MARK: - First Launch

    private func shouldShowFirstLaunch() -> Bool {
        if isUITesting && !CommandLine.arguments.contains("--reset-first-launch") {
            return false
        }
        if CommandLine.arguments.contains("--reset-first-launch") {
            return true
        }
        return !UserDefaults.standard.bool(forKey: "hasCompletedFirstLaunch")
    }

    private func showFirstLaunchFlow() {
        let firstLaunchView = FirstLaunchView(onComplete: { [weak self] in
            self?.dismissFirstLaunch()
            self?.startApp()
        })

        let controller = NSHostingController(rootView: firstLaunchView)
        let window = NSWindow(contentViewController: controller)
        window.title = "Welcome to Mumbli"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 400, height: 350))
        window.setAccessibilityIdentifier("mumbli-first-launch")
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.firstLaunchWindow = window
    }

    private func dismissFirstLaunch() {
        firstLaunchWindow?.orderOut(nil)
        firstLaunchWindow = nil
    }

    // MARK: - App Startup (post first-launch)

    private func startApp() {
        log.log("[AppDelegate] startApp() called")
        if !isUITesting {
            requestPermissions()
            checkGlobeKeySetting()
        }
        setupHotkeyManager()
        setupRetryObserver()
        log.log("[AppDelegate] startApp() completed — hotkey manager running")
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        let controller = MenuBarController(historyManager: historyManager)
        controller.setup()
        menuBarController = controller
    }

    // MARK: - Permissions

    private func requestPermissions() {
        AudioCaptureManager.requestPermission { granted in
            if !granted {
                print("[AppDelegate] Microphone permission denied")
            }
        }

        let trusted = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        )
        if !trusted {
            print("[AppDelegate] Accessibility permission not yet granted")
        }
    }

    // MARK: - Globe Key Setting Check

    private func checkGlobeKeySetting() {
        // The "Press Globe key to" setting is stored in com.apple.HIToolbox.
        // When set to "Do Nothing", the value is either absent or a specific int.
        // When set to anything else (e.g., "Show Emoji & Symbols", "Start Dictation",
        // "Change Input Source"), macOS intercepts the Fn/Globe key before our event tap.
        //
        // We read the AppleFnUsageType from HIToolbox prefs:
        //   0 = Do Nothing
        //   1 = Change Input Source
        //   2 = Show Emoji & Symbols
        //   3 = Start Dictation (macOS built-in)
        // If not 0, warn the user.

        let hiToolboxDefaults = UserDefaults(suiteName: "com.apple.HIToolbox")
        let fnType = hiToolboxDefaults?.integer(forKey: "AppleFnUsageType") ?? -1

        log.log("[AppDelegate] Globe key setting check: AppleFnUsageType = \(fnType)")

        // fnType == 0 means "Do Nothing" which is what we need.
        // fnType == -1 means the key wasn't found (default behavior, usually "Change Input Source").
        // Any non-zero value means the Globe key is mapped to something that will
        // intercept it before our event tap sees it.
        if fnType != 0 {
            log.log("[AppDelegate] Globe key is NOT set to 'Do Nothing' — showing guidance alert")
            showGlobeKeyAlert()
        } else {
            log.log("[AppDelegate] Globe key is set to 'Do Nothing' — good")
        }
    }

    private func showGlobeKeyAlert() {
        let alert = NSAlert()
        alert.messageText = "Globe Key Setup Required"
        alert.informativeText = """
            Mumbli uses the Globe (🌐) key for dictation, but macOS currently intercepts it.

            To fix this:
            1. Open System Settings → Keyboard
            2. Set "Press 🌐 key to" → "Do Nothing"

            Without this change, the Globe key will trigger the macOS input switcher instead of Mumbli.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Keyboard Settings")
        alert.addButton(withTitle: "Later")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            // Open System Settings → Keyboard
            if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - Hotkey Setup

    private func setupHotkeyManager() {
        hotkeyManager.onHoldStart = { [weak self] in
            self?.startDictation(mode: .hold)
        }

        hotkeyManager.onHoldStop = { [weak self] in
            self?.stopDictation()
        }

        hotkeyManager.onHandsFreeToggle = { [weak self] in
            self?.startDictation(mode: .handsFree)
        }

        hotkeyManager.onHandsFreeStop = { [weak self] in
            self?.stopDictation()
        }

        hotkeyManager.start()
    }

    // MARK: - Retry Failed Dictation

    private func setupRetryObserver() {
        NotificationCenter.default.addObserver(
            forName: .mumbliRetryDictation,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  let info = notification.userInfo,
                  let entryIDStr = info["entryID"] as? String,
                  let entryID = UUID(uuidString: entryIDStr),
                  let filename = info["recordingFilename"] as? String,
                  !filename.isEmpty else { return }
            Task { @MainActor in
                await self.retryDictation(entryID: entryID, recordingFilename: filename)
            }
        }
    }

    private func retryDictation(entryID: UUID, recordingFilename: String) async {
        let fileURL = HistoryManager.recordingURL(for: recordingFilename)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            log.log("[Retry] Recording file not found: \(recordingFilename)")
            return
        }

        log.log("[Retry] Reprocessing \(recordingFilename)")

        do {
            // Decode whatever container the recording was saved in (WAV, or
            // compressed Opus/AAC) back to raw PCM for the selected provider.
            guard let pcmData = RecordingManager.shared.loadPCM(filename: recordingFilename) else {
                log.log("[Retry] Could not decode recording: \(recordingFilename)")
                return
            }

            // Transcribe
            let engineRaw = UserDefaults.standard.string(forKey: "dictationEngine") ?? DictationEngine.standard.rawValue
            let engine = DictationEngine(rawValue: engineRaw) ?? .standard
            let transcription = try await transcribe(audioData: pcmData, engine: engine)

            guard !transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                log.log("[Retry] Empty transcription for \(recordingFilename)")
                return
            }

            // Strip hallucinated URLs from raw transcription (Whisper artifact)
            let cleanedTranscription = RepetitionGuard.stripURLs(fromRaw: transcription)

            // Polish
            let polishingEnabled = UserDefaults.standard.object(forKey: "polishingEnabled") as? Bool ?? true
            let finalText: String
            if polishingEnabled {
                let prompt = OpenAIPolishingService.resolvedPrompt()
                let wrappedInput = OpenAIPolishingService.wrapForPolishing(cleanedTranscription)
                // A polish failure must not fail the retry — the transcription is what
                // the user is trying to recover. Degrade to raw instead.
                let polished: String?
                if engine.usesGroqPolish {
                    polished = try? await groqPolishingService.polish(text: wrappedInput, prompt: prompt)
                } else {
                    let model = OpenAIPolishingService.resolvedModel()
                    polished = try? await polishingService.polish(text: wrappedInput, model: model, prompt: prompt)
                }
                if let polished {
                    let guardResult = RepetitionGuard.check(polished: polished, raw: cleanedTranscription)
                    if guardResult.didIntervene {
                        log.log("[Retry] RepetitionGuard intervened: \(guardResult.reason ?? "unknown")")
                        // On retry, just fall back to raw — don't chain another retry
                        finalText = cleanedTranscription
                    } else {
                        finalText = polished.isEmpty ? cleanedTranscription : polished
                    }
                } else {
                    log.log("[Retry] Polish unavailable — resolving with raw transcription")
                    finalText = cleanedTranscription
                }
            } else {
                finalText = cleanedTranscription
            }

            // Save ground-truth transcription alongside recording (original for debugging)
            RecordingManager.shared.saveTranscription(transcription, for: fileURL)

            // Update the failed entry
            historyManager.resolveEntry(id: entryID, text: finalText)
            log.log("[Retry] Successfully reprocessed \(recordingFilename): \(finalText.prefix(80))...")

            if !UserDefaults.standard.bool(forKey: "debugSaveRecordings") {
                RecordingManager.shared.deleteRecording(named: recordingFilename)
            }

        } catch {
            log.log("[Retry] Failed to reprocess \(recordingFilename): \(error)")
        }
    }

    // MARK: - Dictation Flow

    private let log = FileLogger.shared

    private var azureResource: String { UserDefaults.standard.string(forKey: "azureMAIResource") ?? "" }
    private var azureAPIKey: String { KeychainManager.shared.get(key: KeychainManager.azureMAIKey) ?? "" }

    private func makeMAISession() -> MAIStreamingSession {
        MAIStreamingSession(resource: azureResource, apiKey: azureAPIKey)
    }

    private func transcribe(audioData: Data, engine: DictationEngine) async throws -> String {
        switch engine {
        case .maiBatch:
            return try await maiBatchSTTService.transcribe(
                audioData: audioData, resource: azureResource, apiKey: azureAPIKey,
                terms: VocabularyStore.words()
            )
        case .maiStreaming:
            // History retries replay the saved PCM through a new session.
            let stream = makeMAISession()
            for offset in stride(from: 0, to: audioData.count, by: 32_000) {
                stream.append(audioData.subdata(in: offset..<min(offset + 32_000, audioData.count)))
            }
            return try await stream.finish()
        case .fast:
            return try await groqSTTService.transcribe(audioData: audioData)
        case .deepgram:
            return try await deepgramSTTService.transcribe(audioData: audioData)
        case .standard:
            return try await sttService.transcribe(audioData: audioData)
        }
    }

    private func startDictation(mode: ActivationMode, preview: Bool = false) {
        guard captureAttempt == nil else { return }
        let engine = DictationEngine(rawValue: UserDefaults.standard.string(forKey: "dictationEngine") ?? "") ?? .standard
        let stream = !preview && engine == .maiStreaming ? makeMAISession() : nil
        let attempt = CaptureAttempt(mode: mode, preview: preview, engine: engine, stream: stream)
        captureAttempt = attempt
        latestCaptureID = attempt.id
        overlayController.dismiss()

        log.log("[Dictation] startDictation mode=\(mode)")
        audioCaptureManager.startCapture(onPCM: stream.map { $0.append }, onFirstAudio: { [weak self] in
            guard let self, self.captureAttempt?.id == attempt.id else { return }
            self.captureAttempt?.hasAudio = true
            self.log.log("[Dictation] Started capturing audio")
            self.overlayController.show(audioCaptureManager: self.audioCaptureManager, mode: mode)
            if !preview {
                NotificationCenter.default.post(name: .mumbliDictationStarted, object: nil)
            }
        }, onFailure: { [weak self] error in
            self?.captureFailed(id: attempt.id, message: error.localizedDescription)
        })

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.captureAttempt?.id == attempt.id,
                  self.captureAttempt?.hasAudio == false else { return }
            self.captureFailed(id: attempt.id, message: "Microphone did not deliver audio within two seconds.")
        }
    }

    private func captureFailed(id: UUID, message: String) {
        guard let attempt = captureAttempt, attempt.id == id else { return }
        if attempt.mode == .handsFree {
            hotkeyManager.resetState()
        }
        stopDictation(failure: message)
        reportCaptureFailure(message, attempt: attempt)
    }

    private func reportCaptureFailure(_ message: String, attempt: CaptureAttempt) {
        log.log("[Dictation] Capture failed: \(message)")
        if !attempt.preview {
            NotificationCenter.default.post(name: .mumbliDictationError, object: nil, userInfo: ["error": message])
        }
        if latestCaptureID == attempt.id {
            let label = attempt.hasAudio ? "Recording interrupted" : "Microphone unavailable"
            overlayController.showError(message: message, label: label, recordingSaved: false)
        }
    }

    private func stopDictation(failure: String? = nil) {
        guard let attempt = captureAttempt else { return }
        captureAttempt = nil
        let releaseTimer = PipelineTimer()
        if attempt.stream != nil { releaseTimer.mark("stt_start") }

        // Stop accepting microphone buffers before querying the focused app.
        // The completion runs on main after this method has captured the target.
        var capturedTarget: TextInjector.CapturedTarget?
        audioCaptureManager.stopCapture { [weak self] audio, captureError in
            guard let self else { return }
            if let message = failure ?? captureError?.localizedDescription {
                attempt.stream?.cancel()
                if failure == nil { self.reportCaptureFailure(message, attempt: attempt) }
                guard !attempt.preview, !audio.isEmpty, !self.isSilence(audio) else { return }
                let url = RecordingManager.shared.saveRecording(pcmData: audio)
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                self.historyManager.addFailedEntry(recordingFilename: url.lastPathComponent)
                if self.latestCaptureID == attempt.id {
                    self.overlayController.showError(message: message, label: "Recording interrupted", recordingSaved: true)
                }
                return
            }
            if attempt.preview {
                if self.latestCaptureID == attempt.id { self.overlayController.dismiss(afterDelay: 0.3) }
                return
            }
            self.processDictation(audio, attempt: attempt, target: capturedTarget, releaseTimer: releaseTimer)
        }
        log.log("[Dictation] stopDictation called")
        if !attempt.preview && failure == nil {
            capturedTarget = TextInjector.captureFocusedTarget()
        }
        if attempt.hasAudio, !attempt.preview {
            NotificationCenter.default.post(name: .mumbliDictationStopped, object: nil)
        }
    }

    private func processDictation(_ capturedAudio: Data, attempt: CaptureAttempt, target capturedTarget: TextInjector.CapturedTarget?, releaseTimer: PipelineTimer) {
        guard !capturedAudio.isEmpty else {
            attempt.stream?.cancel()
            log.log("[Dictation] No audio captured")
            if latestCaptureID == attempt.id {
                overlayController.showError(message: "No microphone audio was captured.", label: "No microphone audio", recordingSaved: false)
            }
            return
        }
        log.log("[Dictation] Captured target before async: \(capturedTarget?.description ?? "nil")")

        // Log current frontmost app at capture time
        let frontApp = NSWorkspace.shared.frontmostApplication
        log.log("[Dictation] Frontmost app at capture: \(frontApp?.bundleIdentifier ?? "nil") pid=\(frontApp?.processIdentifier ?? -1)")

        // Switch overlay to processing state (keeps it visible during transcription + polishing)
        if latestCaptureID == attempt.id {
            if !attempt.hasAudio { overlayController.show(mode: attempt.mode) }
            overlayController.showProcessing()
        }

        let silent = isSilence(capturedAudio)
        if silent { attempt.stream?.cancel() }
        // Finalize in parallel with local recording compression.
        let finalTranscript = silent ? nil : attempt.stream.map { stream in
            Task.detached { try await stream.finish() }
        }

        // Always save recording (needed for retry on failure; useful for benchmarking)
        let savedURL = RecordingManager.shared.saveRecording(pcmData: capturedAudio)
        let recordingFilename = savedURL.lastPathComponent
        log.log("[Dictation] Saved recording: \(recordingFilename)")

        let timer = attempt.engine.usesAzure ? releaseTimer : PipelineTimer()
        let audioDurationSec = Double(capturedAudio.count) / (16000.0 * 2.0)

        // Reject pure silence before sending to STT (prevents hallucinations).
        // This is a terminal outcome — no history entry is created and there is
        // nothing to retry — so the recording is cleaned up here rather than
        // left orphaned on disk.
        if silent {
            log.log("[Dictation] Audio is silence — skipping transcription")
            if !UserDefaults.standard.bool(forKey: "debugSaveRecordings") {
                RecordingManager.shared.deleteRecording(named: recordingFilename)
            }
            if latestCaptureID == attempt.id {
                overlayController.showError(message: "No voice was captured.", label: "No voice captured", recordingSaved: false)
            }
            return
        }

        Task {
            do {
                // Step 1: Transcribe audio
                let engine = attempt.engine
                log.log("[Dictation] Engine: \(engine.displayName) — Sending \(capturedAudio.count) bytes")
                let transcription: String
                if let finalTranscript {
                    transcription = try await finalTranscript.value
                } else {
                    timer.mark("stt_start")
                    transcription = try await transcribe(audioData: capturedAudio, engine: engine)
                }
                timer.mark("stt_end")

                guard !transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    log.log("[Dictation] Empty transcription received")
                    if engine.usesAzure {
                        throw NSError(domain: "Mumbli.Dictation", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "Azure returned no text for this recording."
                        ])
                    }
                    // Also terminal: no history entry, nothing to retry.
                    if !UserDefaults.standard.bool(forKey: "debugSaveRecordings") {
                        RecordingManager.shared.deleteRecording(named: recordingFilename)
                    }
                    if latestCaptureID == attempt.id { overlayController.dismiss(afterDelay: 0.3) }
                    return
                }

                log.log("[Dictation] Raw transcription: \(transcription)")

                // Strip hallucinated URLs from raw transcription (Whisper artifact)
                let cleanedTranscription = RepetitionGuard.stripURLs(fromRaw: transcription)

                // Save ground-truth transcription alongside recording (original for debugging)
                RecordingManager.shared.saveTranscription(transcription, for: savedURL)

                // Step 2: Polish (if enabled)
                let polishingEnabled = UserDefaults.standard.object(forKey: "polishingEnabled") as? Bool ?? true
                let finalText: String
                let polishModel: String
                /// True when polishing was requested but unreachable, so `finalText` is
                /// the unpolished transcription. The dictation still succeeds.
                var polishFailed = false
                if polishingEnabled {
                    let prompt = OpenAIPolishingService.resolvedPrompt()
                    let wrappedInput = OpenAIPolishingService.wrapForPolishing(cleanedTranscription)
                    timer.mark("polish_start")
                    // Polishing is cosmetic — a polish failure must never cost the user a
                    // transcription that already succeeded. Degrade to the raw text instead
                    // of throwing to the catch below, which would mark the whole dictation
                    // failed. (A Groq model deprecation did exactly that on 2026-08-17.)
                    let polished: String?
                    do {
                        if engine.usesGroqPolish {
                            polishModel = "groq-\(GroqPolishingService.model)"
                            log.log("[Dictation] Sending transcription to Groq for polishing (model=\(GroqPolishingService.model))")
                            polished = try await groqPolishingService.polish(text: wrappedInput, prompt: prompt)
                        } else {
                            let model = OpenAIPolishingService.resolvedModel()
                            polishModel = model
                            log.log("[Dictation] Sending transcription to OpenAI for polishing (model=\(model))")
                            polished = try await polishingService.polish(text: wrappedInput, model: model, prompt: prompt)
                        }
                    } catch {
                        log.log("[Dictation] Polish failed (\(error.localizedDescription)) — injecting raw transcription")
                        polished = nil
                    }
                    timer.mark("polish_end")

                    if let polished {
                        log.log("[Dictation] Polished result: \(polished)")

                        // Safety guard: detect hallucination, length explosion, tag leakage
                        let guardResult = RepetitionGuard.check(polished: polished, raw: cleanedTranscription)
                        if guardResult.didIntervene && engine.usesGroqPolish {
                            // Groq output rejected — retry with GPT-5.4 Nano as fallback.
                            // Retry failures degrade to raw rather than failing the dictation.
                            log.log("[Dictation] RepetitionGuard intervened: \(guardResult.reason ?? "unknown") — retrying with gpt-5.4-nano")
                            timer.mark("polish_retry_start")
                            let retryPolished = try? await polishingService.polish(
                                text: wrappedInput,
                                model: PolishingModel.gpt5_4_nano.rawValue,
                                prompt: prompt
                            )
                            timer.mark("polish_retry_end")
                            if let retryPolished {
                                log.log("[Dictation] Retry polished result: \(retryPolished)")
                                let retryGuard = RepetitionGuard.check(polished: retryPolished, raw: cleanedTranscription)
                                if retryGuard.didIntervene {
                                    log.log("[Dictation] Retry also rejected (\(retryGuard.reason ?? "unknown")) — falling back to raw transcription")
                                    finalText = cleanedTranscription
                                } else {
                                    finalText = retryPolished.isEmpty ? cleanedTranscription : retryPolished
                                }
                            } else {
                                log.log("[Dictation] Retry request failed — falling back to raw transcription")
                                finalText = cleanedTranscription
                                polishFailed = true
                            }
                        } else if guardResult.didIntervene {
                            log.log("[Dictation] RepetitionGuard intervened: \(guardResult.reason ?? "unknown") — falling back to raw transcription")
                            finalText = guardResult.text.isEmpty ? cleanedTranscription : guardResult.text
                        } else {
                            finalText = polished.isEmpty ? cleanedTranscription : polished
                        }
                    } else {
                        // Polish unavailable (network, auth, model deprecation). The
                        // transcription is good — inject it as-is. No guard, no retry:
                        // there is nothing to validate and the retry would likely fail too.
                        finalText = cleanedTranscription
                        polishFailed = true
                    }
                } else {
                    log.log("[Dictation] Polishing disabled, using raw transcription")
                    polishModel = "none"
                    timer.mark("polish_start")
                    timer.mark("polish_end")
                    finalText = cleanedTranscription
                }
                if polishFailed {
                    log.log("[Dictation] NOTE: injecting unpolished transcription — polish was unavailable")
                }
                log.log("[Dictation] Final text to inject: \(finalText)")

                // Log state just before injection
                let preInjectFrontApp = NSWorkspace.shared.frontmostApplication
                log.log("[Dictation] Pre-inject frontmost app: \(preInjectFrontApp?.bundleIdentifier ?? "nil") pid=\(preInjectFrontApp?.processIdentifier ?? -1)")
                log.log("[Dictation] Captured target app available=\(capturedTarget != nil)")

                // Step 3: Inject into the pre-captured target and save
                log.log("[Dictation] Calling textInjector.inject()")
                timer.mark("inject_start")
                let result = await textInjector.inject(text: finalText, target: capturedTarget)
                timer.mark("inject_end")
                log.log("[Dictation] TextInjector result: \(result)")

                // Build metrics before persisting so the entry carries its own telemetry.
                let metrics = timer.buildMetrics(
                    audioBytes: capturedAudio.count,
                    audioDurationSec: audioDurationSec,
                    sttProvider: engine.sttProviderLabel,
                    polishModel: polishFailed ? "\(polishModel) (failed)" : polishModel
                )
                let entryID = historyManager.addEntry(
                    text: finalText,
                    recordingFilename: recordingFilename,
                    metrics: metrics
                )
                log.log("[Dictation] Saved to history")

                // Link the signed receipt back to this entry once signing completes.
                ProofOfUseFacade.shared.recordDictation(.init(
                    engine: engine.sttProviderLabel,
                    mode: attempt.mode.proofLabel,
                    audioDurationSec: audioDurationSec,
                    polished: polishingEnabled && !polishFailed
                ), onRecorded: { [weak historyManager] commitment in
                    historyManager?.attachReceipt(id: entryID, commitment: commitment)
                })

                log.log(metrics.jsonLine)

                // The dictation succeeded and its text is safely in history, so the
                // audio no longer needs to exist on disk unless the user opted in
                // (Settings > Debug > Save recordings) — see RecordingManager's
                // doc comment for why every dictation is saved unconditionally up
                // to this point.
                if !UserDefaults.standard.bool(forKey: "debugSaveRecordings") {
                    RecordingManager.shared.deleteRecording(named: recordingFilename)
                }

                if case .failed(let reason) = result {
                    if latestCaptureID == attempt.id {
                        overlayController.showError(message: reason, label: "Paste failed")
                    }
                    return
                }

                NotificationCenter.default.post(
                    name: .mumbliDictationCompleted,
                    object: nil,
                    userInfo: ["text": finalText, "timestamp": Date()]
                )
            } catch {
                log.log("[Dictation] Error in async flow: \(error)")
                log.log("[METRICS] {\"error\":\"\(error.localizedDescription)\",\"total_ms\":\(String(format: "%.1f", timer.totalElapsed()))}")

                // Save a failed entry so the user can retry from history
                let recordingSaved = FileManager.default.fileExists(atPath: savedURL.path)
                if recordingSaved {
                    historyManager.addFailedEntry(recordingFilename: recordingFilename)
                    log.log("[Dictation] Saved failed entry for: \(recordingFilename)")
                }

                NotificationCenter.default.post(
                    name: .mumbliDictationError,
                    object: nil,
                    userInfo: ["error": error.localizedDescription]
                )

                // Show error on overlay (auto-dismisses after 2.5s)
                if latestCaptureID == attempt.id {
                    overlayController.showError(message: error.localizedDescription, recordingSaved: recordingSaved)
                }
                return
            }

            // Dismiss overlay after successful processing
            if latestCaptureID == attempt.id { overlayController.dismiss(afterDelay: 0.3) }
        }
    }

    /// Check if PCM 16-bit audio data is effectively silence (>99% zero samples).
    /// Prevents sending silent audio to STT APIs which causes URL hallucinations.
    private func isSilence(_ pcmData: Data) -> Bool {
        let sampleCount = pcmData.count / 2
        guard sampleCount > 0 else { return true }
        var zeroSamples = 0
        pcmData.withUnsafeBytes { rawBuffer in
            let samples = rawBuffer.bindMemory(to: Int16.self)
            for i in 0..<min(sampleCount, samples.count) {
                if samples[i] == 0 { zeroSamples += 1 }
            }
        }
        let zeroPercent = Double(zeroSamples) / Double(sampleCount) * 100.0
        if zeroPercent > 99.0 {
            log.log("[Dictation] Audio silence check: \(zeroPercent)% zero samples")
            return true
        }
        return false
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let mumbliDictationCompleted = Notification.Name("mumbliDictationCompleted")
    static let mumbliDictationStarted = Notification.Name("mumbliDictationStarted")
    static let mumbliDictationStopped = Notification.Name("mumbliDictationStopped")
    static let mumbliDictationError = Notification.Name("mumbliDictationError")
    static let mumbliRetryDictation = Notification.Name("mumbliRetryDictation")
}
