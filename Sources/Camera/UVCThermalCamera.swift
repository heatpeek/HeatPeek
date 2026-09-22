import AVFoundation
import CoreVideo

enum UVCCameraError: LocalizedError {
    case notFound
    case accessDenied
    case formatMissing
    case configuration(String)
    case disconnected
    case stalled

    var errorDescription: String? {
        switch self {
        case .notFound:
            return String(localized: "The camera is attached, but macOS does not offer it as a video device.")
        case .accessDenied:
            return String(localized: "HeatPeek may not use the camera. Allow it in System Settings under Privacy & Security › Camera.")
        case .formatMissing:
            return String(localized: "The camera does not offer the picture that carries the temperature data.")
        case .configuration(let message):
            return String(localized: "The camera could not be set up: \(message)")
        case .disconnected:
            return String(localized: "The camera was disconnected.")
        case .stalled:
            return String(localized: "The camera stopped sending pictures.")
        }
    }
}

/// A thermal camera that macOS itself presents as a video device.
///
/// Its frames carry the picture on top and the temperatures below, and macOS
/// passes them through untouched — but only when the output asks for the
/// camera's own pixel format and full size. Left to itself, the session
/// falls back to the picture-only format or converts the pixels, and macOS
/// refuses the input-priority preset that would stop it from doing so.
final class UVCThermalCamera: NSObject, ThermalSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    let model: UVCModel
    var capabilities: CameraCapabilities { CameraCapabilities() }

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "com.heatpeek.uvc", qos: .userInteractive)
    private let frameReady = DispatchSemaphore(value: 0)
    private var observers: [NSObjectProtocol] = []

    // Shared between the delivery queue and the capture thread.
    private let lock = NSLock()
    private var latest: ThermalFrame?
    private var lastFrameAt = Date()
    private var receivedAny = false
    private var deviceGone = false
    private var runtimeError: String?
    private var unexpectedBuffer: String?

    /// How long the camera may stay silent. The first frame also waits out
    /// the shutter calibration the camera runs when the stream starts.
    private static let firstFrameTimeout: TimeInterval = 15
    private static let frameTimeout: TimeInterval = 5

    private static let pixelFormat = kCVPixelFormatType_422YpCbCr8_yuvs

    init(model: UVCModel) {
        self.model = model
    }

    func start() throws {
        try Self.requestAccess()
        guard let device = Self.findDevice(for: model) else { throw UVCCameraError.notFound }
        let rows = model.sensorHeight * 2
        let candidates = device.formats.filter {
            let dims = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return Int(dims.width) == model.sensorWidth && Int(dims.height) == rows
        }
        guard let format = candidates.first(where: {
            $0.formatDescription.mediaSubType.rawValue == Self.pixelFormat
        }) ?? candidates.first else {
            throw UVCCameraError.formatMissing
        }

        do {
            session.beginConfiguration()
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                throw UVCCameraError.configuration(String(localized: "the device was refused as input"))
            }
            session.addInput(input)

            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else {
                throw UVCCameraError.configuration(String(localized: "no video output could be added"))
            }
            session.addOutput(output)
            guard output.availableVideoPixelFormatTypes.contains(Self.pixelFormat) else {
                throw UVCCameraError.formatMissing
            }
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Self.pixelFormat,
                kCVPixelBufferWidthKey as String: model.sensorWidth,
                kCVPixelBufferHeightKey as String: rows,
            ]

            try device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
            session.commitConfiguration()
            // Set once more after the session has applied its own choice.
            try device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
        } catch let error as UVCCameraError {
            throw error
        } catch {
            throw UVCCameraError.configuration(error.localizedDescription)
        }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                                            object: device, queue: nil) { [weak self] _ in
            self?.withLock { $0.deviceGone = true }
            self?.frameReady.signal()
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                            object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.withLock { $0.runtimeError = error?.localizedDescription ?? "runtime error" }
            self?.frameReady.signal()
        })

        withLock { $0.lastFrameAt = Date() }
        session.startRunning()
    }

    func nextFrame() throws -> ThermalFrame? {
        _ = frameReady.wait(timeout: .now() + 0.25)
        lock.lock(); defer { lock.unlock() }
        if deviceGone { throw UVCCameraError.disconnected }
        if let runtimeError { throw UVCCameraError.configuration(runtimeError) }
        if let frame = latest {
            latest = nil
            return frame
        }
        let limit = receivedAny ? Self.frameTimeout : Self.firstFrameTimeout
        if Date().timeIntervalSince(lastFrameAt) > limit {
            if let unexpectedBuffer {
                throw UVCCameraError.configuration(String(localized: "macOS delivers \(unexpectedBuffer)"))
            }
            throw UVCCameraError.stalled
        }
        return nil
    }

    // No such commands over the video path yet; the camera runs its shutter
    // on its own schedule and stays in its default range.
    func triggerShutter() throws {}
    func setGain(high: Bool) throws {}

    func close() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        output.setSampleBufferDelegate(nil, queue: nil)
        if session.isRunning { session.stopRunning() }
    }

    deinit { close() }

    // MARK: - Delivery

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let type = CVPixelBufferGetPixelFormatType(buffer)
        // Anything else would decode to nonsense rather than fail visibly.
        guard type == Self.pixelFormat, width == model.sensorWidth, height == model.sensorHeight * 2,
              CVPixelBufferGetPlaneCount(buffer) == 0 else {
            withLock { $0.unexpectedBuffer = "\(Self.fourCC(type)) \(width)×\(height)" }
            return
        }

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let frame = ThermalFrame.parse(base: base.assumingMemoryBound(to: UInt8.self),
                                       width: model.sensorWidth, height: model.sensorHeight,
                                       bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                       thermalFirstRow: model.sensorHeight)
        withLock {
            $0.latest = frame
            $0.lastFrameAt = Date()
            $0.receivedAny = true
        }
        frameReady.signal()
    }

    // MARK: - Helpers

    private func withLock(_ body: (UVCThermalCamera) -> Void) {
        lock.lock(); body(self); lock.unlock()
    }

    /// Blocks the capture thread until the user has answered; only the
    /// first connection of a camera like this ever asks.
    private static func requestAccess() throws {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return
        case .notDetermined:
            let answered = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .video) { granted = $0; answered.signal() }
            answered.wait()
            if !granted { throw UVCCameraError.accessDenied }
        default:
            throw UVCCameraError.accessDenied
        }
    }

    /// macOS names a UVC device "UVC Camera VendorID_3034 ProductID_22576",
    /// the IDs in decimal. A camera whose name says otherwise is still taken
    /// if it is the only one offering the stacked format.
    private static func findDevice(for model: UVCModel) -> AVCaptureDevice? {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video,
                                                       position: .unspecified).devices
        if let named = devices.first(where: {
            number(after: "VendorID_", in: $0.modelID) == model.vendorID
                && number(after: "ProductID_", in: $0.modelID) == model.productID
        }) {
            return named
        }
        let stacked = devices.filter { device in
            device.formats.contains {
                let dims = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                return Int(dims.width) == model.sensorWidth && Int(dims.height) == model.sensorHeight * 2
            }
        }
        return stacked.count == 1 ? stacked[0] : nil
    }

    private static func number(after key: String, in text: String) -> Int? {
        guard let range = text.range(of: key) else { return nil }
        return Int(text[range.upperBound...].prefix(while: \.isNumber))
    }

    private static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? String(code)
    }
}
