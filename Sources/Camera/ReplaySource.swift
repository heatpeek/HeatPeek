#if DEBUG
import Foundation

/// Plays back frames recorded from a camera over the video path, so the whole
/// app can be exercised without the camera on the desk.
///
/// Point `HEATPEEK_REPLAY` at one or more folders (separated by colons) of raw
/// 256×384 `yuvs` frames, as the HeatPeek Probe writes them. Each folder shows
/// up as an attached camera, with the capabilities of a real one.
final class ReplaySource: ThermalSource {
    private static let width = 256
    private static let height = 192
    private static let bytesPerRow = width * 2
    private static let frameBytes = bytesPerRow * height * 2
    private static let interval: TimeInterval = 1.0 / 25

    private let frames: [Data]
    private var index = 0
    private var due = Date()

    var capabilities: CameraCapabilities { CameraCapabilities() }

    static func configured() -> [AttachedCamera] {
        guard let value = ProcessInfo.processInfo.environment["HEATPEEK_REPLAY"], !value.isEmpty else {
            return []
        }
        let folders = value.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        return folders.enumerated().map { offset, url in
            let name = folders.count > 1 ? "P2 Pro replay \(offset + 1)" : "P2 Pro replay"
            return AttachedCamera(name: name, link: .replay(url))
        }
    }

    init(folder: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bin" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        frames = files.compactMap { try? Data(contentsOf: $0) }.filter { $0.count == Self.frameBytes }
        guard !frames.isEmpty else { throw UVCCameraError.formatMissing }
    }

    func start() throws { due = Date() }

    func nextFrame() throws -> ThermalFrame? {
        let wait = due.timeIntervalSinceNow
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        due = max(due, Date().addingTimeInterval(-Self.interval)) + Self.interval
        let data = frames[index]
        index = (index + 1) % frames.count
        return data.withUnsafeBytes { raw in
            ThermalFrame.parse(base: raw.bindMemory(to: UInt8.self).baseAddress!,
                               width: Self.width, height: Self.height,
                               bytesPerRow: Self.bytesPerRow, thermalFirstRow: Self.height)
        }
    }

    func triggerShutter() throws {}
    func setGain(high: Bool) throws {}
    func close() {}
}
#endif
