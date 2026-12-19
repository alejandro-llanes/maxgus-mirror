@preconcurrency import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// Descriptor for a local macOS camera discovered via `AVFoundation`
/// (FaceTime HD, Continuity Camera / iPhone, USB webcams).
public struct MacCameraDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let isExternal: Bool

    public init(id: String, name: String, isExternal: Bool) {
        self.id = id
        self.name = name
        self.isExternal = isExternal
    }
}

/// Enumerates local macOS camera devices via `AVFoundation`.
public enum MacCameraCatalog {
    public static func listDevices() -> [MacCameraDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) {
            types.append(.continuityCamera)
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        )
        return session.devices.map { dev in
            MacCameraDevice(
                id: dev.uniqueID,
                name: dev.localizedName,
                isExternal: dev.deviceType == .external
            )
        }
    }
}

public enum MacCameraError: Error, LocalizedError, Sendable {
    case permissionDenied
    case noCameraAvailable
    case captureSetupFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Camera access denied. Grant permission in System Settings → Privacy & Security → Camera."
        case .noCameraAvailable:
            "No camera found on this Mac."
        case .captureSetupFailed(let msg):
            "Camera capture setup failed: \(msg)"
        }
    }
}

/// Captures frames from a chosen macOS camera via `AVFoundation` and hardware-encodes
/// them to low-latency JPEG frames for the dedicated `maxgus-mirror-camera/1` QUIC/UDP link.
public final class MacCameraBridge: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let captureQueue = DispatchQueue(label: "com.maxgus.mirror.camera-capture", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var session: AVCaptureSession?
    private var onJPEGFrame: (@Sendable (Data) -> Void)?
    private var minFrameInterval: CFTimeInterval = 1.0 / 30.0
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var jpegQuality: CGFloat = 0.78

    public override init() {
        super.init()
    }

    deinit {
        stop()
    }

    /// Requests macOS camera authorization if not yet granted.
    public static func ensureAuthorization() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Starts capturing from `deviceID` (or the default Mac camera if nil/empty) and invokes
    /// `onFrame` with each JPEG-encoded video frame.
    public func start(
        deviceID: String?,
        width: Int = 1280,
        height: Int = 720,
        fps: Int = 30,
        onFrame: @escaping @Sendable (Data) -> Void
    ) throws {
        stop()

        let device: AVCaptureDevice?
        if let deviceID, !deviceID.isEmpty {
            device = AVCaptureDevice(uniqueID: deviceID) ?? AVCaptureDevice.default(for: .video)
        } else {
            device = AVCaptureDevice.default(for: .video)
        }
        guard let camera = device else {
            throw MacCameraError.noCameraAvailable
        }

        let captureSession = AVCaptureSession()
        captureSession.beginConfiguration()
        if width >= 1920 && captureSession.canSetSessionPreset(.hd1920x1080) {
            captureSession.sessionPreset = .hd1920x1080
        } else if width >= 1280 && captureSession.canSetSessionPreset(.hd1280x720) {
            captureSession.sessionPreset = .hd1280x720
        } else if captureSession.canSetSessionPreset(.vga640x480) {
            captureSession.sessionPreset = .vga640x480
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: camera)
        } catch {
            captureSession.commitConfiguration()
            throw MacCameraError.captureSetupFailed(error.localizedDescription)
        }
        guard captureSession.canAddInput(input) else {
            captureSession.commitConfiguration()
            throw MacCameraError.captureSetupFailed("Cannot attach camera input")
        }
        captureSession.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)

        guard captureSession.canAddOutput(output) else {
            captureSession.commitConfiguration()
            throw MacCameraError.captureSetupFailed("Cannot attach video data output")
        }
        captureSession.addOutput(output)
        captureSession.commitConfiguration()

        self.minFrameInterval = 1.0 / Double(max(10, min(60, fps)))
        self.lastFrameTimestamp = 0
        self.jpegQuality = width >= 1920 ? 0.72 : 0.78
        self.onJPEGFrame = onFrame
        self.session = captureSession

        captureQueue.async {
            captureSession.startRunning()
        }
    }

    public func stop() {
        let active = session
        session = nil
        onJPEGFrame = nil
        if let active {
            captureQueue.async {
                if active.isRunning {
                    active.stopRunning()
                }
            }
        }
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let handler = onJPEGFrame,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastFrameTimestamp < minFrameInterval * 0.85 {
            return
        }
        lastFrameTimestamp = now

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let options: [CIImageRepresentationOption: Any] = [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: jpegQuality,
        ]
        if let jpegData = ciContext.jpegRepresentation(of: ciImage, colorSpace: colorSpace, options: options) {
            handler(jpegData)
        }
    }
}
