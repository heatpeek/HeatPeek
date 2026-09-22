import Foundation
import IOKit

/// What a camera can be told to do beyond streaming. The interface shows a
/// control only when the camera on the other end understands it.
struct CameraCapabilities: Equatable {
    /// A manual shutter calibration on request.
    var shutter = false
    /// Switching between the two measuring ranges.
    var gainSwitch = false
    /// Switching off resets the USB device, the only thing that stops the
    /// P3 from firing its shutter while idle.
    var resetsOnPowerOff = false
}

/// A thermal camera as the capture loop sees it. Every call happens on the
/// capture thread, which owns the device from `start()` until `close()`.
protocol ThermalSource: AnyObject {
    var capabilities: CameraCapabilities { get }
    func start() throws
    /// The next decoded frame, or nil when none was ready. Coming back empty
    /// rather than blocking indefinitely keeps a stop request responsive.
    func nextFrame() throws -> ThermalFrame?
    func triggerShutter() throws
    func setGain(high: Bool) throws
    func close()
}

/// A camera model HeatPeek drives through macOS's own video path.
struct UVCModel {
    let name: String
    let vendorID: Int
    let productID: Int
    let sensorWidth: Int
    let sensorHeight: Int

    static let p2Pro = UVCModel(name: "P2 Pro", vendorID: 0x0BDA, productID: 0x5830,
                                sensorWidth: 256, sensorHeight: 192)
    static let all: [UVCModel] = [.p2Pro]
}

/// One row of the supported-device table.
struct SupportedModel: Hashable {
    let name: String
    let vendorID: Int
    let productID: Int
    let width: Int
    let height: Int

    static let all: [SupportedModel] =
        P3Model.all.map { SupportedModel(name: $0.name, vendorID: $0.vendorID, productID: $0.productID,
                                         width: $0.sensorWidth, height: $0.sensorHeight) }
        + UVCModel.all.map { SupportedModel(name: $0.name, vendorID: $0.vendorID, productID: $0.productID,
                                            width: $0.sensorWidth, height: $0.sensorHeight) }
}

/// A camera plugged in right now.
struct AttachedCamera: Hashable, Identifiable {
    enum Link: Hashable {
        /// The vendor protocol over IOUSBHost, keyed by USB product ID.
        case vendorUSB(productID: Int)
        /// macOS's video path, keyed by USB product ID.
        case uvc(productID: Int)
        #if DEBUG
        /// Frames recorded from a camera, played back from a folder.
        case replay(URL)
        #endif
    }

    let name: String
    let link: Link

    var id: String {
        switch link {
        case .vendorUSB(let pid): return String(format: "usb-%04x", pid)
        case .uvc(let pid): return String(format: "uvc-%04x", pid)
        #if DEBUG
        case .replay(let url): return "replay-" + url.path
        #endif
        }
    }
}

/// Finds attached cameras and opens them.
enum CameraCatalog {
    /// Cameras attached right now, found by their USB IDs in the I/O
    /// registry. That needs no camera permission, so an owner of a P3 alone
    /// is never asked for one.
    static func attached() -> [AttachedCamera] {
        var found: [AttachedCamera] = []
        for model in P3Model.all where isPresent(model.vendorID, model.productID) {
            found.append(AttachedCamera(name: model.name, link: .vendorUSB(productID: model.productID)))
        }
        for model in UVCModel.all where isPresent(model.vendorID, model.productID) {
            found.append(AttachedCamera(name: model.name, link: .uvc(productID: model.productID)))
        }
        #if DEBUG
        found += ReplaySource.configured()
        #endif
        return found
    }

    static func open(_ camera: AttachedCamera) throws -> ThermalSource {
        switch camera.link {
        case .vendorUSB(let pid):
            guard let model = P3Model.all.first(where: { $0.productID == pid }) else {
                throw P3CameraError.deviceNotFound
            }
            return P3Source(camera: try P3Camera.open(model: model))
        case .uvc(let pid):
            guard let model = UVCModel.all.first(where: { $0.productID == pid }) else {
                throw UVCCameraError.notFound
            }
            return UVCThermalCamera(model: model)
        #if DEBUG
        case .replay(let url):
            return try ReplaySource(folder: url)
        #endif
        }
    }

    private static func isPresent(_ vendorID: Int, _ productID: Int) -> Bool {
        guard let service = P3Camera.findDeviceService(vendorID: vendorID, productID: productID) else {
            return false
        }
        IOObjectRelease(service)
        return true
    }
}

/// The P3/P1 driver behind the common camera interface.
final class P3Source: ThermalSource {
    let camera: P3Camera
    private var buffer: [UInt8]

    init(camera: P3Camera) {
        self.camera = camera
        buffer = [UInt8](repeating: 0, count: camera.model.frameReadSize)
    }

    var capabilities: CameraCapabilities {
        CameraCapabilities(shutter: true, gainSwitch: true, resetsOnPowerOff: true)
    }

    func start() throws {
        try camera.readDeviceInfo()
        try camera.startStreaming()
    }

    func nextFrame() throws -> ThermalFrame? {
        guard try camera.readFrame(into: &buffer) else { return nil }
        return ThermalFrame.parse(buffer: buffer, model: camera.model)
    }

    func triggerShutter() throws { try camera.triggerShutter() }
    func setGain(high: Bool) throws { try camera.setGain(high: high) }
    func close() { camera.close() }
}
