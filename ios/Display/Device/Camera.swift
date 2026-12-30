import AVFoundation
import CoreImage
import UIKit

enum LensSource: String, CaseIterable, Identifiable {
    case phone = "iPhone"
    case glasses = "Glasses"
    var id: Self { self }
    var symbol: String { self == .phone ? "iphone" : "eyeglasses" }
}

/// Time on the iPhone host clock, established before buffering or dispatch.
/// A frame with unknown timing can be previewed locally only.
struct CameraFrame {
    let pixels: CVPixelBuffer
    let hostTime: CMTime

    static func phoneTime(_ pts: CMTime, clock: CMClock?, received: CMTime) -> CMTime {
        guard pts.isNumeric, received.isNumeric, let clock else { return .invalid }
        let time = clock.convertTime(pts, to: CMClock.hostTimeClock)
        guard time.isNumeric, time.epoch == received.epoch, time <= received else { return .invalid }
        return time
    }
}

/// Attach a new delegate for each capture generation. Late deliveries retain the
/// old generation and cannot become the next source's "latest frame".
final class PhoneCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.codexdisplay.phone")
    private let session = AVCaptureSession()
    private let frame: @MainActor (CameraFrame) -> Void
    private var previous: Double = 0
    init(frame: @escaping @MainActor (CameraFrame) -> Void) { self.frame = frame }

    func start(report: @escaping @MainActor (String) -> Void) {
        queue.async {
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                let input = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(input)
            else {
                Task { @MainActor in report("No camera available. Choose another source or attach a photo.") }
                return
            }
            self.session.beginConfiguration()
            self.session.sessionPreset = .hd1280x720
            self.session.addInput(input)
            let out = AVCaptureVideoDataOutput()
            out.alwaysDiscardsLateVideoFrames = true
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            guard self.session.canAddOutput(out) else {
                self.session.commitConfiguration()
                Task { @MainActor in report("The camera is busy. Close other camera apps and try again.") }
                return
            }
            self.session.addOutput(out)
            if let link = out.connection(with: .video), link.isVideoRotationAngleSupported(90) {
                link.videoRotationAngle = 90
            }
            out.setSampleBufferDelegate(self, queue: self.queue)
            self.session.commitConfiguration()
            self.session.startRunning()
            if !self.session.isRunning { Task { @MainActor in report("Camera startup failed. Try again.") } }
        }
    }

    func stop() {
        queue.async {
            self.session.stopRunning()
            self.session.outputs.forEach { self.session.removeOutput($0) }
            self.session.inputs.forEach { self.session.removeInput($0) }
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        let now = CACurrentMediaTime()
        guard now - previous > 0.062, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        previous = now
        let time = CameraFrame.phoneTime(
            sampleBuffer.presentationTimeStamp, clock: session.synchronizationClock, received: CMClock.hostTimeClock.time)
        Task { @MainActor [frame] in frame(CameraFrame(pixels: buffer, hostTime: time)) }
    }
}

@MainActor
protocol PhoneVideoInput: AnyObject {
    var authorized: Bool { get }
    func requestAccess() async -> Bool
    func start(frame: @escaping @MainActor (CameraFrame) -> Void, report: @escaping @MainActor (String) -> Void)
    func stop()
}

@MainActor
private final class SystemPhoneVideo: PhoneVideoInput {
    private var camera: PhoneCamera?
    var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }
    func requestAccess() async -> Bool { await AVCaptureDevice.requestAccess(for: .video) }

    func start(frame: @escaping @MainActor (CameraFrame) -> Void, report: @escaping @MainActor (String) -> Void) {
        let device = PhoneCamera(frame: frame)
        camera = device
        device.start(report: report)
    }

    func stop() {
        camera?.stop()
        camera = nil
    }
}

@MainActor
final class Viewfinder: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var source = LensSource.phone
    @Published private(set) var active = false
    @Published private var shareStart: CMTime?
    var sharing: Bool { shareStart != nil }
    @Published private(set) var snapshot: UIImage?
    @Published private(set) var origin: String?
    @Published var problem: String?
    private let phone: any PhoneVideoInput
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private(set) var generation = UUID()
    private var lastPreview = 0.0
    private var timeout: Task<Void, Never>?
    private var pendingAction: Task<Void, Never>?
    private let glasses: GlassesController
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onVideo: ((Bool) -> Void)?
    var onEvent: ((String) -> Void)?
    var onBreak: ((GlassesController.Interruption) -> Void)?
    private var started = 0.0

    init(glasses: GlassesController, phone: (any PhoneVideoInput)? = nil) {
        self.glasses = glasses
        self.phone = phone ?? SystemPhoneVideo()
        // Both the guided check and this viewfinder use the same DAT camera.
        glasses.onCameraEvent = { [weak self] event in self?.onEvent?(event) }
        glasses.onDisconnect = { [weak self] interruption in
            guard let self else { return }
            switch interruption {
            case .camera(let reason):
                // The guided hardware check owns its own camera lifecycle.
                guard self.source == .glasses, self.active else { return }
                self.stop()
                self.problem = reason
            case .connection(let reason):
                // A photo can be imported while Glasses is selected. Only
                // invalidate a live glasses stream or its selected still.
                if self.source == .glasses, self.active || self.origin == LensSource.glasses.rawValue {
                    self.stop()
                    self.problem = reason
                }
            }
            self.onBreak?(interruption)
        }
    }

    func select(_ next: LensSource) {
        guard next != source else { return }
        stop()
        source = next
        problem = nil
    }

    private func checkPhoneAccess() -> Bool {
        guard source == .phone, !phone.authorized else { return true }
        onEvent?("Camera interrupted")
        stop()
        problem = "Allow camera access in Settings or choose Glasses."
        return false
    }

    func start() async {
        guard !active else { return }
        stop()
        problem = nil
        active = true
        started = CACurrentMediaTime()
        let id = generation
        let receive: @MainActor (CameraFrame) -> Void = { [weak self] frame in
            guard let self, self.generation == id, self.active, self.checkPhoneAccess() else { return }
            let now = CACurrentMediaTime()
            let buffer = frame.pixels
            if let start = self.shareStart {
                guard frame.hostTime.isNumeric, frame.hostTime.epoch == start.epoch else {
                    self.onEvent?("Camera interrupted")
                    self.stop()
                    self.problem = "Couldn’t verify the video timing. Restart the camera before sharing."
                    return
                }
                guard frame.hostTime > start else { return }
                self.onFrame?(buffer)
            }
            guard now - self.lastPreview >= 0.08 else { return }
            let ciImage = CIImage(cvPixelBuffer: buffer)
            guard let cg = self.ci.createCGImage(ciImage, from: ciImage.extent) else { return }
            if self.source == .phone && self.image == nil {
                self.onEvent?("iPhone first frame · \(Int((now-self.started)*1000)) ms")
            }
            self.image = UIImage(cgImage: cg)
            self.lastPreview = now
        }
        if source == .glasses {
            glasses.configure()
            guard glasses.connected else {
                onEvent?("Camera interrupted")
                problem = glasses.status
                stop()
                return
            }
            glasses.onFrame = receive
            await glasses.startCamera()
            return
        } else {
            onEvent?("Opening iPhone")
            let allowed = await phone.requestAccess()
            guard generation == id, active, checkPhoneAccess() else { return }
            guard allowed else {
                onEvent?("Camera interrupted")
                problem = "Allow camera access in Settings or choose Glasses."
                stop()
                return
            }
            phone.start(frame: receive) { [weak self] error in
                guard self?.generation == id else { return }
                self?.onEvent?("Camera interrupted")
                self?.stop()
                self?.problem = error
            }
        }
        guard generation == id, active else { return }
        timeout = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.generation == id, self.active, self.checkPhoneAccess() else { return }
                let stalled =
                    self.image == nil
                    ? CACurrentMediaTime() - self.started > 20
                    : CACurrentMediaTime() - self.lastPreview > 4
                if stalled {
                    self.onEvent?("Camera interrupted")
                    self.stop()
                    self.problem = "No recent iPhone frame. Restart the camera or choose another source."
                    return
                }
            }
        }
    }

    @discardableResult
    func startSharing() -> Task<Void, Never> { authorizePreview(share: true) }

    @discardableResult
    func take() -> Task<Void, Never> {
        if sharing { stopSharing() }
        return authorizePreview(share: false)
    }

    func cancelPendingAction() {
        pendingAction?.cancel()
        pendingAction = nil
    }

    func stopSharing() {
        cancelPendingAction()
        guard sharing else { return }
        shareStart = nil
        onVideo?(false)
        onEvent?("Live video stopped")
    }

    // Bind the tap to this preview before scheduling any asynchronous work.
    // A new tap, removal, source change or ended call invalidates the result.
    private func authorizePreview(share: Bool) -> Task<Void, Never> {
        cancelPendingAction()
        let stale = "No recent frame. Wait for a fresh preview or restart the camera."
        guard active, let selected = image else {
            if problem == nil { problem = stale }
            return Task {}
        }
        let id = generation
        let timestamp = lastPreview
        if !share { onEvent?("Still requested") }
        let action = Task { [weak self] in
            guard let self, !Task.isCancelled, self.generation == id, self.active else { return }
            if self.source == .glasses {
                guard await self.glasses.recheckCameraPermission() else { return }
            }
            guard !Task.isCancelled, self.generation == id, self.active, self.checkPhoneAccess() else { return }
            self.pendingAction = nil
            guard CACurrentMediaTime() - timestamp < 1.5 else {
                self.problem = stale
                self.onEvent?(share ? "Stale preview · video rejected" : "Stale preview · still rejected")
                return
            }
            self.problem = nil
            if share {
                self.shareStart = CMClock.hostTimeClock.time
                self.onVideo?(true)
                if self.sharing { self.onEvent?("Live video started") }
            } else {
                let name = self.source.rawValue
                self.stop()
                self.snapshot = selected
                self.origin = name
                self.onEvent?("Frame selected · " + name)
            }
        }
        pendingAction = action
        return action
    }

    func attach(_ image: UIImage, name: String = "Photo") {
        stop()
        problem = nil
        snapshot = image
        origin = name
    }
    func remove() {
        cancelPendingAction()
        snapshot = nil
        origin = nil
    }
    func stop() {
        generation = UUID()
        timeout?.cancel()
        if sharing { stopSharing() }
        if active && source == .phone { onEvent?("Closed iPhone") }
        active = false
        phone.stop()
        glasses.onFrame = nil
        if glasses.cameraInUse { glasses.stopCamera() }
        image = nil
        lastPreview = 0
        remove()
    }
    static func encode(_ image: UIImage) -> Data? {
        let scale = min(1, 1536 / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        // Redrawing strips location and original file metadata.
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.84)
    }
}
