import SwiftUI
import UIKit
import AVFoundation

/// The Scan screen's own camera. The capture session is set up and started while Scan is open,
/// so tapping Camera shows a live picture at once instead of waiting for the system camera to
/// build a session from scratch. It stops when Scan is left or the app goes to the background.
final class ShelfCameraEngine: NSObject, @unchecked Sendable {
    static let shared = ShelfCameraEngine()

    let session = AVCaptureSession()
    /// All session work happens here, off the main thread.
    private let queue = DispatchQueue(label: "shelfmark.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var configured = false
    private(set) var device: AVCaptureDevice?
    /// The zoom factor that gives the ordinary 1× lens on a multi-lens camera.
    private(set) var baseZoom: CGFloat = 1
    /// Reads the phone's physical orientation, so sideways shots come out sideways. Main thread only.
    @MainActor private var rotation: AVCaptureDevice.RotationCoordinator?
    private var photoHandler: ((UIImage?) -> Void)?
    private var movieHandler: ((URL?) -> Void)?

    static var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    /// Sets up and starts the session. Cheap to call again; does nothing without camera permission.
    func warmUp() {
        guard Self.authorized else { return }
        queue.async {
            self.configureIfNeeded()
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    /// Stops the session (and the green camera indicator) unless a video is being recorded.
    func coolDown() {
        queue.async {
            if self.session.isRunning && !self.movieOutput.isRecording { self.session.stopRunning() }
        }
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        // A multi-lens camera switches to the close-focus lens by itself, like the system camera.
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        guard let device = types.lazy.compactMap({ t in found.first { $0.deviceType == t } }).first,
              let input = try? AVCaptureDeviceInput(device: device) else { return }

        session.beginConfiguration()
        session.sessionPreset = .photo
        guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        session.addOutput(photoOutput)
        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
            movieOutput.maxRecordedDuration = CMTime(seconds: 120, preferredTimescale: 600)
        }
        photoOutput.maxPhotoQualityPrioritization = .balanced
        session.commitConfiguration()
        // About 12 megapixels: plenty to read spines, without the size of a 48 MP frame. Read after
        // the commit, so the .photo preset's format is the active one.
        applyPhotoSize(device)

        // Open at the ordinary 1× lens rather than the ultra-wide a multi-lens camera starts on.
        // Only when the virtual camera starts on the ultra-wide; a wide + telephoto dual camera
        // already starts at 1× and its first switch-over is to the telephoto.
        let startsUltraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        let base = startsUltraWide ? (device.virtualDeviceSwitchOverVideoZoomFactors.first.map { CGFloat(truncating: $0) } ?? 1) : 1
        if (try? device.lockForConfiguration()) != nil {
            device.videoZoomFactor = min(max(base, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.unlockForConfiguration()
        }
        self.device = device
        self.baseZoom = base
        configured = true
        Task { @MainActor in
            self.rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        }
    }

    /// Photo mode uses the full-resolution photo format; video mode the ordinary video format.
    /// About 12 megapixels from what the active format offers. Called on `queue`.
    private func applyPhotoSize(_ device: AVCaptureDevice) {
        let dims = device.activeFormat.supportedMaxPhotoDimensions
        if let best = dims.filter({ $0.width <= 4032 }).max(by: { $0.width < $1.width }) ?? dims.first {
            photoOutput.maxPhotoDimensions = best
        }
    }

    func setVideoMode(_ on: Bool) {
        queue.async {
            guard self.configured else { return }
            let preset: AVCaptureSession.Preset = on ? .high : .photo
            guard self.session.sessionPreset != preset, self.session.canSetSessionPreset(preset) else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = preset
            self.session.commitConfiguration()
            // The preset changes the active format; size photos again for it.
            if !on, let device = self.device { self.applyPhotoSize(device) }
        }
    }

    /// Zoom relative to the 1× lens (1 = normal), within what the camera allows.
    func zoom(to factor: CGFloat) {
        queue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            let z = factor * self.baseZoom
            device.videoZoomFactor = min(max(z, device.minAvailableVideoZoomFactor), min(device.maxAvailableVideoZoomFactor, self.baseZoom * 6))
            device.unlockForConfiguration()
        }
    }

    @MainActor private var captureAngle: CGFloat { rotation?.videoRotationAngleForHorizonLevelCapture ?? 90 }

    @MainActor func capturePhoto(_ completion: @escaping @MainActor (UIImage?) -> Void) {
        let angle = captureAngle
        queue.async {
            guard self.session.isRunning, self.photoHandler == nil else {
                Task { @MainActor in completion(nil) }
                return
            }
            if let c = self.photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            let settings = AVCapturePhotoSettings()
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = .balanced
            self.photoHandler = { image in Task { @MainActor in completion(image) } }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    var isRecording: Bool { movieOutput.isRecording }

    @MainActor func startRecording(_ started: @escaping @MainActor (Bool) -> Void) {
        let angle = captureAngle
        queue.async {
            guard self.session.isRunning, !self.movieOutput.isRecording,
                  self.movieOutput.connection(with: .video) != nil else {
                Task { @MainActor in started(false) }
                return
            }
            if let c = self.movieOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
            Task { @MainActor in started(true) }
        }
    }

    @MainActor func stopRecording(_ completion: @escaping @MainActor (URL?) -> Void) {
        queue.async {
            guard self.movieOutput.isRecording else {
                Task { @MainActor in completion(nil) }
                return
            }
            self.movieHandler = { url in Task { @MainActor in completion(url) } }
            self.movieOutput.stopRecording()
        }
    }
}

extension ShelfCameraEngine: AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap { UIImage(data: $0) }
        queue.async {
            let handler = self.photoHandler
            self.photoHandler = nil
            handler?(image)
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        // Hitting the two-minute limit reports an error but still leaves a finished file.
        let finished = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        queue.async {
            let handler = self.movieHandler
            self.movieHandler = nil
            if let handler {
                handler(finished ? outputFileURL : nil)
            } else if finished {
                // Recording stopped by itself (time limit): deliver through the screen's listener.
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .shelfCameraRecordingEnded, object: outputFileURL)
                }
            }
        }
    }
}

extension Notification.Name {
    static let shelfCameraRecordingEnded = Notification.Name("ShelfCameraRecordingEnded")
}

/// Live camera picture.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        // The app is portrait-only, so the picture stays upright as drawn.
        if let c = v.previewLayer.connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        return v
    }

    func updateUIView(_ v: PreviewView, context: Context) {
        if let c = v.previewLayer.connection, c.isVideoRotationAngleSupported(90), c.videoRotationAngle != 90 { c.videoRotationAngle = 90 }
    }
}

/// Full-screen shelf camera: a photo, or a video panned along the shelf.
struct ShelfCameraScreen: View {
    let title: String
    let onFinish: (CameraPicker.Result?) -> Void

    private let engine = ShelfCameraEngine.shared
    @State private var videoMode = false
    @State private var recording = false
    @State private var seconds = 0
    @State private var busy = false
    @State private var flash = false
    @State private var zoom: CGFloat = 1
    @State private var pinchStart: CGFloat = 1
    @State private var timer: Timer?
    @State private var done = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: engine.session)
                .ignoresSafeArea(edges: .horizontal)
                .gesture(MagnificationGesture()
                    .onChanged { v in
                        zoom = min(max(pinchStart * v, 1), 6)
                        engine.zoom(to: zoom)
                    }
                    .onEnded { _ in pinchStart = zoom })
            if flash { Color.white.opacity(0.6).ignoresSafeArea().allowsHitTesting(false) }

            VStack {
                HStack {
                    Button("Cancel") { finish(nil) }
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .disabled(recording)
                        .opacity(recording ? 0.4 : 1)
                    Spacer()
                    Text(recording ? timeText : title)
                        .font(Theme.mono(13, weight: .bold))
                        .foregroundStyle(recording ? .red : .white)
                    Spacer()
                    Text(zoom > 1.05 ? String(format: "%.1f×", zoom) : "1×")
                        .font(Theme.mono(13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 60, alignment: .trailing)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.black.opacity(0.5))
                Spacer()
                VStack(spacing: 18) {
                    if !recording {
                        HStack(spacing: 28) {
                            modeButton("PHOTO", on: !videoMode) { setVideo(false) }
                            modeButton("VIDEO", on: videoMode) { setVideo(true) }
                        }
                    }
                    Button(action: { shutter() }) {
                        ZStack {
                            Circle().strokeBorder(.white, lineWidth: 4).frame(width: 76, height: 76)
                            if videoMode {
                                RoundedRectangle(cornerRadius: recording ? 6 : 30)
                                    .fill(.red)
                                    .frame(width: recording ? 30 : 60, height: recording ? 30 : 60)
                            } else {
                                Circle().fill(.white).frame(width: 62, height: 62)
                            }
                        }
                    }
                    .disabled(busy)
                    .accessibilityLabel(videoMode ? (recording ? "Stop recording" : "Start recording") : "Take photo")
                    Text(videoMode ? "Pan slowly along the shelf, left to right." : "Fit the whole shelf, end to end.")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.bottom, 28)
                .padding(.top, 16)
                .frame(maxWidth: .infinity)
                .background(.black.opacity(0.5))
            }
        }
        .statusBarHidden()
        .onAppear { engine.warmUp(); engine.setVideoMode(false); engine.zoom(to: 1) }
        .onDisappear { timer?.invalidate() }
        // The two-minute limit stops a recording by itself; this delivers it (once).
        .onReceive(NotificationCenter.default.publisher(for: .shelfCameraRecordingEnded)) { note in
            guard !done, let url = note.object as? URL else { return }
            recording = false
            busy = false
            timer?.invalidate()
            finish(.video(url))
        }
    }

    private var timeText: String { String(format: "● %d:%02d / 2:00", seconds / 60, seconds % 60) }

    private func modeButton(_ label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(Theme.mono(13, weight: .bold))
                .foregroundStyle(on ? Theme.signal : .white.opacity(0.7))
        }
    }

    private func setVideo(_ on: Bool) {
        guard videoMode != on else { return }
        videoMode = on
        engine.setVideoMode(on)
    }

    @MainActor private func shutter() {
        if videoMode {
            if recording {
                busy = true
                timer?.invalidate()
                engine.stopRecording { url in
                    // nil: the recording had already stopped at the time limit, and arrives by notification.
                    guard let url else { return }
                    busy = false
                    recording = false
                    finish(.video(url))
                }
            } else {
                busy = true
                engine.startRecording { started in
                    busy = false
                    guard started else { return }
                    recording = true
                    seconds = 0
                    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                        Task { @MainActor in seconds += 1 }
                    }
                }
            }
        } else {
            busy = true
            withAnimation(.easeOut(duration: 0.08)) { flash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { withAnimation { flash = false } }
            engine.capturePhoto { image in
                busy = false
                if let image { finish(.photo(image)) }
            }
        }
    }

    private func finish(_ result: CameraPicker.Result?) {
        guard !done else { return }
        done = true
        onFinish(result)
    }
}
