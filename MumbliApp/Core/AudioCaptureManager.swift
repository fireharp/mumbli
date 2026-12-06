import AVFoundation
import Combine
import CoreAudio

/// Captures a specific microphone and delivers 16 kHz mono PCM for dictation.
@MainActor
final class AudioCaptureManager {
    @Published private(set) var audioLevel: Float = 0

    private let sessionQueue = DispatchQueue(label: "com.mumbli.audio-session", qos: .userInitiated)
    private var capture: Capture?

    static func requestPermission(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    func startCapture(
        onPCM: ((Data) -> Void)? = nil,
        onFirstAudio: @escaping () -> Void = {},
        onFailure: @escaping (Error) -> Void = { _ in }
    ) {
        guard capture == nil else { return }
        let selectedUID = UserDefaults.standard.string(forKey: "selectedMicrophoneID")
        let capture = Capture(onPCM: onPCM, onAudio: { [weak self] capture, level, isFirst in
            guard let self, self.capture === capture else { return }
            self.audioLevel = level
            if isFirst { onFirstAudio() }
        }, onFailure: { [weak self] capture, error in
            guard let self, self.capture === capture else { return }
            onFailure(error)
        })
        self.capture = capture
        sessionQueue.async {
            do {
                try capture.start(selectedUID: selectedUID)
            } catch {
                capture.reportFailure(error)
            }
        }
    }

    func stopCapture(completion: @escaping (Data, Error?) -> Void = { _, _ in }) {
        guard let capture else {
            DispatchQueue.main.async { completion(Data(), nil) }
            return
        }
        self.capture = nil
        capture.stopAcceptingSamples()
        sessionQueue.async {
            let (audio, error) = capture.stop()
            DispatchQueue.main.async {
                FileLogger.shared.log("[AudioCapture] Stopped with \(audio.count) PCM bytes")
                completion(audio, error)
            }
        }
        audioLevel = 0
    }
}

private final class Capture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    // Hardware and observers are owned by the manager's session queue.
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var observers: [NSObjectProtocol] = []
    private let sampleQueue = DispatchQueue(label: "com.mumbli.audio-samples", qos: .userInitiated)
    private let onPCM: ((Data) -> Void)?
    private let onAudio: @MainActor (Capture, Float, Bool) -> Void
    private let onFailure: @MainActor (Capture, Error) -> Void

    // Sample data and health state are confined to sampleQueue.
    private var acceptingSamples = true
    private var audio = Data()
    private var smoothedLevel: Float = 0
    private var lastSampleTime: DispatchTime?
    private var watchdog: DispatchSourceTimer?
    private var terminalError: Error?

    init(
        onPCM: ((Data) -> Void)?,
        onAudio: @escaping @MainActor (Capture, Float, Bool) -> Void,
        onFailure: @escaping @MainActor (Capture, Error) -> Void
    ) {
        self.onPCM = onPCM
        self.onAudio = onAudio
        self.onFailure = onFailure
    }

    private var shouldStart: Bool {
        sampleQueue.sync { acceptingSamples }
    }

    func start(selectedUID: String?) throws {
        guard shouldStart else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw AudioCaptureError.permissionDenied
        }
        let selected = selectedUID.flatMap { AVCaptureDevice(uniqueID: $0) }
            .flatMap { $0.isConnected && $0.hasMediaType(.audio) ? $0 : nil }
        guard let device = selected ?? Self.builtInMicrophone() ?? AVCaptureDevice.default(for: .audio) else {
            throw AudioCaptureError.unavailable
        }

        guard shouldStart else { return }
        let input = try AVCaptureDeviceInput(device: device)
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        self.session = session
        self.output = output
        guard session.canAddInput(input) else { throw AudioCaptureError.unavailable }
        session.addInput(input)
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard session.canAddOutput(output) else { throw AudioCaptureError.unavailable }
        session.addOutput(output)

        observeInterruptions(session: session, deviceID: device.uniqueID)
        guard shouldStart else { return }
        let deviceName = device.localizedName
        DispatchQueue.main.async {
            FileLogger.shared.log("[AudioCapture] Opening input \(deviceName)")
        }
        session.startRunning()
        guard session.isRunning else { throw AudioCaptureError.unavailable }
    }

    private func observeInterruptions(session: AVCaptureSession, deviceID: String) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] notification in
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
                self?.reportFailure(error ?? AudioCaptureError.interrupted)
            },
            center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: nil) { [weak self] _ in
                self?.reportFailure(AudioCaptureError.interrupted)
            },
            center.addObserver(forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: nil) { [weak self] notification in
                guard (notification.object as? AVCaptureDevice)?.uniqueID == deviceID else { return }
                self?.reportFailure(AudioCaptureError.disconnected)
            }
        ]
    }

    private static func builtInMicrophone() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.microphone, .external]
        } else {
            types = [.builtInMicrophone, .externalUnknown]
        }
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified).devices
        return devices.first { device in
            let uid = device.uniqueID as CFString
            var deviceID = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let status = withUnsafePointer(to: uid) { qualifier in
                AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                           UInt32(MemoryLayout<CFString>.size), qualifier, &size, &deviceID)
            }
            guard status == noErr, deviceID != kAudioObjectUnknown else { return false }
            address.mSelector = kAudioDevicePropertyTransportType
            var transport: UInt32 = 0
            size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr
                && transport == kAudioDeviceTransportTypeBuiltIn
        }
    }

    func stopAcceptingSamples() {
        // Keep samples already queued at release and reject later deliveries.
        sampleQueue.async {
            self.acceptingSamples = false
            self.watchdog?.cancel()
        }
    }

    func stop() -> (Data, Error?) {
        if let session, session.isRunning { session.stopRunning() }
        output?.setSampleBufferDelegate(nil, queue: nil)
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        output = nil
        session = nil
        return sampleQueue.sync {
            (audio, terminalError)
        }
    }

    func reportFailure(_ error: Error) {
        sampleQueue.async { self.fail(error) }
    }

    private func fail(_ error: Error) {
        guard terminalError == nil else { return }
        terminalError = error
        watchdog?.cancel()
        DispatchQueue.main.async { self.onFailure(self, error) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard acceptingSamples, terminalError == nil else { return }
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0 else { return }
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              stream.mFormatID == kAudioFormatLinearPCM, stream.mSampleRate == 16000,
              stream.mChannelsPerFrame == 1, stream.mBitsPerChannel == 16,
              stream.mBytesPerFrame == 2, stream.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              stream.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              let buffer = CMSampleBufferGetDataBuffer(sample) else {
            fail(AudioCaptureError.unexpectedFormat)
            return
        }

        let byteCount = frames * 2
        var pcm = Data(count: byteCount)
        let status = pcm.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: byteCount, destination: bytes.baseAddress!)
        }
        guard status == noErr else {
            fail(AudioCaptureError.unexpectedFormat)
            return
        }

        let isFirst = audio.isEmpty
        audio.append(pcm)
        onPCM?(pcm)
        lastSampleTime = .now()
        let power = pcm.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).reduce(Float(0)) { sum, sample in
                let value = Float(sample) / 32768
                return sum + value * value
            }
        } / Float(frames)
        let decibels = 10 * log10f(max(power, 1e-14))
        smoothedLevel = 0.3 * max(0, min(1, (decibels + 50) / 50)) + 0.7 * smoothedLevel
        let level = smoothedLevel
        DispatchQueue.main.async {
            self.onAudio(self, level, isFirst)
        }
        if isFirst { monitorSampleDelivery() }
    }

    private func monitorSampleDelivery() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.acceptingSamples, let lastSampleTime = self.lastSampleTime,
                  lastSampleTime + .milliseconds(1500) <= .now() else { return }
            self.fail(AudioCaptureError.interrupted)
        }
        watchdog = timer
        timer.resume()
    }
}

private enum AudioCaptureError: LocalizedError {
    case permissionDenied, unavailable, unexpectedFormat, interrupted, disconnected

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Microphone access is off"
        case .unavailable: return "Microphone unavailable"
        case .unexpectedFormat: return "Unsupported microphone format"
        case .interrupted: return "Microphone recording was interrupted"
        case .disconnected: return "Microphone disconnected"
        }
    }
}
