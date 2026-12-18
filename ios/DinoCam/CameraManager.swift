import AVFoundation
import CoreImage
import UIKit

enum Resolution: String, CaseIterable, Identifiable {
    case vga = "480p", hd720 = "720p", hd1080 = "1080p", uhd = "4K"
    var id: String { rawValue }
    var preset: AVCaptureSession.Preset {
        switch self {
        case .vga: return .vga640x480
        case .hd720: return .hd1280x720
        case .hd1080: return .hd1920x1080
        case .uhd: return .hd4K3840x2160
        }
    }
}

/// Камера: захват кадров, поворот по горизонту, зум, фонарик, кодирование в JPEG.
final class CameraManager: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let previewLayer = AVCaptureVideoPreviewLayer()

    @Published var authorized = false
    @Published var denied = false
    @Published var position: AVCaptureDevice.Position = .back
    @Published var zoom: CGFloat = 1
    @Published var minZoom: CGFloat = 1
    @Published var maxZoom: CGFloat = 1
    @Published var torchOn = false
    @Published var hasTorch = false

    /// Вызывается с готовым JPEG (из фоновой очереди).
    var onJPEG: ((Data) -> Void)?
    /// Можно ли сейчас отправлять кадр (контроль скорости).
    var canSend: (() -> Bool)?

    private let sessionQueue = DispatchQueue(label: "dinocam.session")
    private let videoQueue = DispatchQueue(label: "dinocam.video", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservers: [NSKeyValueObservation] = []

    private var resolution: Resolution = .hd720
    private var fps = 30
    private var mirror = false
    private var quality: CGFloat = 0.7
    private var wideFactor: CGFloat = 1   // какой videoZoomFactor соответствует «1×»
    private var configured = false

    override init() {
        super.init()
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspect
    }

    // MARK: запуск

    func start(resolution: Resolution, fps: Int, mirror: Bool, quality: Double) {
        self.resolution = resolution
        self.fps = fps
        self.mirror = mirror
        self.quality = CGFloat(quality)
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorized = true
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    self.authorized = ok
                    self.denied = !ok
                    if ok { self.configureAndRun() }
                }
            }
        default:
            denied = true
        }
    }

    private func configureAndRun() {
        sessionQueue.async {
            if !self.configured {
                self.session.beginConfiguration()
                self.applyPreset()
                self.output.alwaysDiscardsLateVideoFrames = true
                self.output.setSampleBufferDelegate(self, queue: self.videoQueue)
                if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
                self.session.commitConfiguration()
                self.configured = true
                self.useCamera(self.position)
            }
            if !self.session.isRunning { self.session.startRunning() }
        }
    }

    func resume() {
        sessionQueue.async {
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func applyPreset() {
        var p = resolution.preset
        if !session.canSetSessionPreset(p) { p = .hd1280x720 }
        if session.canSetSessionPreset(p) { session.sessionPreset = p }
    }

    // MARK: выбор камеры

    private func bestDevice(_ pos: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = pos == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInWideAngleCamera, .builtInTrueDepthCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: pos).devices
        for t in types {
            if let d = found.first(where: { $0.deviceType == t }) { return d }
        }
        return found.first
    }

    private func useCamera(_ pos: AVCaptureDevice.Position) {
        guard let device = bestDevice(pos), let newInput = try? AVCaptureDeviceInput(device: device) else { return }
        session.beginConfiguration()
        if let old = input { session.removeInput(old) }
        if session.canAddInput(newInput) {
            session.addInput(newInput)
            input = newInput
        } else if let old = input {
            session.addInput(old)
        }
        applyPreset()
        session.commitConfiguration()

        let d = input?.device ?? device
        configureFPS(d)
        applyMirror()

        // У «склеенных» камер (ультраширик + широкий) зум 1× — это первая точка переключения.
        let hasUltraWide = d.deviceType == .builtInTripleCamera || d.deviceType == .builtInDualWideCamera
        let wf = hasUltraWide ? CGFloat(d.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 1) : 1
        wideFactor = wf
        if let _ = try? d.lockForConfiguration() {
            d.videoZoomFactor = max(d.minAvailableVideoZoomFactor, min(wf, d.maxAvailableVideoZoomFactor))
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            d.unlockForConfiguration()
        }
        let minZ = d.minAvailableVideoZoomFactor / wf
        let maxZ = min(d.maxAvailableVideoZoomFactor, 15 * wf) / wf
        let torch = d.hasTorch

        DispatchQueue.main.async {
            self.position = pos
            self.minZoom = minZ
            self.maxZoom = maxZ
            self.zoom = 1
            self.hasTorch = torch
            self.torchOn = false
            self.setupRotation(for: d)
        }
    }

    func flip() {
        let next: AVCaptureDevice.Position = position == .back ? .front : .back
        sessionQueue.async { self.useCamera(next) }
    }

    // MARK: поворот (кадры всегда «по горизонту», как держишь телефон)

    private func setupRotation(for device: AVCaptureDevice) {
        rotationObservers.removeAll()
        let c = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = c
        rotationObservers.append(c.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] c, _ in
            let a = c.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async {
                if let conn = self?.previewLayer.connection, conn.isVideoRotationAngleSupported(a) { conn.videoRotationAngle = a }
            }
        })
        rotationObservers.append(c.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] c, _ in
            let a = c.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async {
                if let conn = self?.output.connection(with: .video), conn.isVideoRotationAngleSupported(a) { conn.videoRotationAngle = a }
            }
        })
    }

    // MARK: настройки

    func setResolution(_ r: Resolution) {
        resolution = r
        sessionQueue.async {
            guard self.configured else { return }
            self.session.beginConfiguration()
            self.applyPreset()
            self.session.commitConfiguration()
            if let d = self.input?.device { self.configureFPS(d) }
        }
    }

    func setFPS(_ f: Int) {
        fps = f
        sessionQueue.async { if let d = self.input?.device { self.configureFPS(d) } }
    }

    func setMirror(_ m: Bool) {
        mirror = m
        sessionQueue.async { self.applyMirror() }
    }

    func setQuality(_ q: Double) {
        videoQueue.async { self.quality = CGFloat(q) }
    }

    private func configureFPS(_ d: AVCaptureDevice) {
        let maxRate = d.activeFormat.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30
        let rate = max(1, min(Double(fps), maxRate))
        let dur = CMTime(value: 1, timescale: CMTimeScale(rate))
        if let _ = try? d.lockForConfiguration() {
            d.activeVideoMinFrameDuration = dur
            d.activeVideoMaxFrameDuration = dur
            d.unlockForConfiguration()
        }
    }

    private func applyMirror() {
        guard let conn = output.connection(with: .video), conn.isVideoMirroringSupported else { return }
        conn.automaticallyAdjustsVideoMirroring = false
        conn.isVideoMirrored = mirror
    }

    func setZoom(_ display: CGFloat) {
        let wf = wideFactor
        sessionQueue.async {
            guard let d = self.input?.device else { return }
            let f = max(d.minAvailableVideoZoomFactor, min(display * wf, min(d.maxAvailableVideoZoomFactor, 15 * wf)))
            if let _ = try? d.lockForConfiguration() {
                d.videoZoomFactor = f
                d.unlockForConfiguration()
            }
            DispatchQueue.main.async { self.zoom = f / wf }
        }
    }

    /// Отключить отрисовку превью (экономия батареи в тёмном режиме). Кадры на ПК идут дальше.
    func setPreviewEnabled(_ on: Bool) {
        DispatchQueue.main.async { self.previewLayer.connection?.isEnabled = on }
    }

    func toggleTorch() {
        sessionQueue.async {
            guard let d = self.input?.device, d.hasTorch else { return }
            let on = d.torchMode != .on
            if let _ = try? d.lockForConfiguration() {
                if on { try? d.setTorchModeOn(level: 0.6) } else { d.torchMode = .off }
                d.unlockForConfiguration()
            }
            DispatchQueue.main.async { self.torchOn = on }
        }
    }

    // MARK: кадры

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let canSend = canSend, canSend(),
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: pb)
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpeg = ciContext.jpegRepresentation(of: image, colorSpace: colorSpace, options: [key: quality]) else { return }
        onJPEG?(jpeg)
    }
}
