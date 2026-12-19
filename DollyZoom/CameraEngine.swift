import AVFoundation
import Vision
import CoreImage
import CoreMotion
import Photos
import UIKit

enum CamMode { case video, photo, dolly }
enum DollyDir { case backward, forward }

// Bộ xử lý camera: thu hình 4K, theo dõi vật thể bằng Vision, cắt/zoom số, bù xoay, ghi video
final class CameraEngine: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    // ===== Trạng thái cho giao diện =====
    @Published var zoom: Double = 1
    @Published var trackRect: CGRect?          // khung vật thể (toạ độ 0-1 trên màn hình, gốc trên-trái)
    @Published var trackLost = false
    @Published var hasSubject = false
    @Published var isRecording = false
    @Published var recSeconds = 0
    @Published var message: String?

    // ===== Cài đặt (được sao chép sang biến cfg để luồng camera đọc) =====
    @Published var mode: CamMode = .video { didSet { cfgMode = mode; resetTracking() } }
    @Published var dir: DollyDir = .backward { didSet { cfgDir = dir; resetTracking() } }
    @Published var useStab = true { didSet { cfgStab = useStab } }
    @Published var useGimbal = true { didSet { cfgGimbal = useGimbal } }
    @Published var zMax: Double = 4 { didSet { cfgZMax = zMax; resetIdleZoom() } }
    @Published var manualZoom: Double = 1 { didSet { cfgManual = manualZoom } }

    private var cfgMode: CamMode = .video
    private var cfgDir: DollyDir = .backward
    private var cfgStab = true
    private var cfgGimbal = true
    private var cfgZMax = 4.0
    private var cfgManual = 1.0

    // ===== Camera =====
    weak var displayLayer: AVSampleBufferDisplayLayer?
    private let queue = DispatchQueue(label: "dollyzoom.camera")
    private let session = AVCaptureSession()
    private let videoOut = AVCaptureVideoDataOutput()
    private var audioOut: AVCaptureAudioDataOutput?

    private let ciContext = CIContext()
    private let outW = 1920, outH = 1080          // kích thước video xuất ra
    private var outPool: CVPixelBufferPool?
    private var smallBuf: CVPixelBuffer?           // ảnh nhỏ dùng để theo dõi
    private var lastRaw: CVPixelBuffer?
    private var lastParams: Params?

    // ===== Theo dõi vật thể =====
    private let seqHandler = VNSequenceRequestHandler()
    private var request: VNTrackObjectRequest?
    private var lastGood: VNDetectedObjectObservation?
    private var pendingSel: (rect: CGRect, fx: CGFloat, fy: CGFloat)?
    private var tActive = false
    private var tLost = false
    private var size0: CGFloat = 1                 // kích thước vật thể lúc chọn
    private var sRel: CGFloat = 1                  // tỉ lệ kích thước hiện tại / ban đầu
    private var subj = CGPoint(x: 0.5, y: 0.5)     // tâm vật thể (toạ độ 0-1, gốc dưới-trái)
    private var curBox = CGRect.zero
    private var selFx: CGFloat = 0.5, selFy: CGFloat = 0.5
    private var trackZ0 = 1.0
    private var zoomCur = 1.0
    private var center: CGPoint?
    private var lastWin = CGRect(x: 0, y: 0, width: 1, height: 1)
    private let lock = NSLock()

    // ===== Giả lập gimbal: bù xoay roll =====
    private let motion = CMMotionManager()
    private var rollLP: Double?
    private var rollCorr = 0.0
    private var rollSm = 0.0
    private let recLock = NSLock()

    // ===== Ghi hình =====
    private var writer: AVAssetWriter?
    private var vIn: AVAssetWriterInput?
    private var aIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var recording = false
    private var sessionStarted = false
    private var startPTS = CMTime.zero
    private var recTimer: Timer?

    struct Params { var cx: CGFloat; var cy: CGFloat; var w: CGFloat; var roll: CGFloat }

    // ===== Khởi động =====
    func start() {
        outPool = makePool(outW, outH)
        startMotion()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.applyOrientation() }

        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { self.toast("Camera access denied"); return }
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.queue.async { self.configure(); self.session.startRunning() }
                DispatchQueue.main.async { self.applyOrientation() }
            }
        }
    }

    private func configure() {
        session.beginConfiguration()
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let inp = try? AVCaptureDeviceInput(device: dev), session.canAddInput(inp) else {
            session.commitConfiguration(); toast("Cannot open the camera"); return
        }
        session.addInput(inp)
        session.sessionPreset = session.canSetSessionPreset(.hd4K3840x2160) ? .hd4K3840x2160 : .hd1920x1080

        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOut.alwaysDiscardsLateVideoFrames = true
        videoOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        videoOut.connection(with: .video)?.videoOrientation = .landscapeRight

        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let mic = AVCaptureDevice.default(for: .audio),
           let micIn = try? AVCaptureDeviceInput(device: mic), session.canAddInput(micIn) {
            session.addInput(micIn)
            let ao = AVCaptureAudioDataOutput()
            ao.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(ao) { session.addOutput(ao); audioOut = ao }
        }
        session.commitConfiguration()

        if (try? dev.lockForConfiguration()) != nil {
            dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            dev.unlockForConfiguration()
        }
    }

    // Xoay video theo hướng cầm máy (hai chiều ngang)
    private func applyOrientation() {
        let o = UIDevice.current.orientation
        let v: AVCaptureVideoOrientation? = o == .landscapeLeft ? .landscapeRight : (o == .landscapeRight ? .landscapeLeft : nil)
        guard let vo = v else { return }
        queue.async { self.videoOut.connection(with: .video)?.videoOrientation = vo }
    }

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 60.0
        motion.startDeviceMotionUpdates(to: OperationQueue()) { [weak self] m, _ in
            guard let self = self, let g = m?.gravity else { return }
            if hypot(g.x, g.y) < 0.6 { return }
            let a = atan2(g.x, -g.y)
            guard let lp = self.rollLP else { self.rollLP = a; return }
            var d = a - lp
            d = atan2(sin(d), cos(d))
            self.rollLP = lp + d * 0.04                     // thành phần chậm = hướng cố ý
            self.rollCorr = max(-0.08, min(0.08, -d))       // thành phần nhanh = rung, bù ngược lại
        }
    }

    // ===== Thao tác từ giao diện =====
    func clearSubject() { resetTracking() }

    func resetTracking() {
        queue.async {
            self.request = nil; self.tActive = false; self.pendingSel = nil
            self.lastGood = nil; self.center = nil; self.tLost = false
            self.zoomCur = self.idleZoom()
            DispatchQueue.main.async { self.trackRect = nil; self.hasSubject = false; self.trackLost = false }
        }
    }

    private func resetIdleZoom() {
        queue.async { if !self.tActive { self.zoomCur = self.idleZoom() } }
    }

    private func idleZoom() -> Double {
        if cfgMode != .dolly { return cfgManual }
        return cfgDir == .backward ? 1 : cfgZMax
    }

    // Người dùng kéo khung chọn vật thể (toạ độ 0-1 trên màn hình, gốc trên-trái)
    func select(uv: CGRect) {
        lock.lock(); let w = lastWin; lock.unlock()
        let rx = w.minX + uv.minX * w.width
        let rw = uv.width * w.width
        let ry = w.minY + (1 - uv.maxY) * w.height
        let rh = uv.height * w.height
        var r = CGRect(x: rx, y: ry, width: rw, height: rh)
        r = r.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !r.isNull, r.width > 0.01, r.height > 0.01 else { return }
        let fx = uv.midX, fy = 1 - uv.midY
        queue.async { self.pendingSel = (r, fx, fy) }
    }

    func toggleRecord() { isRecording ? stopRecording() : startRecording() }

    // ===== Xử lý từng khung hình =====
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let ao = audioOut, output === ao { appendAudio(sampleBuffer); return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        process(pb, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    private func zoomTarget() -> Double {
        if cfgMode != .dolly { return cfgManual }
        if tActive { return min(max(trackZ0 / Double(sRel), 1), cfgZMax) }
        return cfgDir == .backward ? 1 : cfgZMax
    }

    private func process(_ pb: CVPixelBuffer, pts: CMTime) {
        let W = CGFloat(CVPixelBufferGetWidth(pb)), H = CGFloat(CVPixelBufferGetHeight(pb))
        let src = CIImage(cvPixelBuffer: pb)

        // 1) Theo dõi vật thể trên khung hình gốc (không bị ảnh hưởng bởi zoom)
        if cfgMode == .dolly {
            if let sel = pendingSel {
                pendingSel = nil
                let obs = VNDetectedObjectObservation(boundingBox: sel.rect)
                let r = VNTrackObjectRequest(detectedObjectObservation: obs)
                r.trackingLevel = .accurate
                request = r; lastGood = obs; tActive = true; tLost = false
                size0 = max(0.0001, sqrt(sel.rect.width * sel.rect.height)); sRel = 1
                subj = CGPoint(x: sel.rect.midX, y: sel.rect.midY)
                curBox = sel.rect
                selFx = sel.fx; selFy = sel.fy; trackZ0 = zoomCur; center = nil
                DispatchQueue.main.async { self.hasSubject = true }
            }
            if request != nil { runTracking(src, W, H) }
        }

        // 2) Tính cửa sổ cắt
        zoomCur += (zoomTarget() - zoomCur) * 0.25
        let zEff = CGFloat(zoomCur) * (cfgStab ? 1.12 : 1.0)
        rollSm += (rollCorr - rollSm) * 0.5
        let roll = cfgGimbal ? CGFloat(rollSm) : 0
        let fill = cos(abs(roll)) + sin(abs(roll)) * (W / H)    // hệ số phóng để không lộ góc đen khi xoay
        let w = 1 / (zEff * fill)

        var tx: CGFloat = 0.5, ty: CGFloat = 0.5
        if cfgMode == .dolly && tActive && cfgGimbal {
            tx = subj.x + (0.5 - selFx) * w                     // giữ vật thể ở đúng vị trí đã chọn
            ty = subj.y + (0.5 - selFy) * w
        }
        tx = min(max(tx, w / 2), 1 - w / 2)
        ty = min(max(ty, w / 2), 1 - w / 2)
        let k: CGFloat = cfgStab ? 0.12 : 0.25
        if center == nil { center = CGPoint(x: tx, y: ty) }
        center!.x += (tx - center!.x) * k
        center!.y += (ty - center!.y) * k

        let p = Params(cx: center!.x, cy: center!.y, w: w, roll: roll)
        let win = CGRect(x: p.cx - w / 2, y: p.cy - w / 2, width: w, height: w)
        lock.lock(); lastWin = win; lock.unlock()
        lastRaw = pb; lastParams = p

        // 3) Vẽ ra bộ đệm đầu ra
        guard let pool = outPool else { return }
        var out: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: 6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &out) == kCVReturnSuccess, let ob = out else { return }
        ciContext.render(compose(src, W, H, p, CGFloat(outW), CGFloat(outH)), to: ob)

        display(ob, pts: pts)
        record(ob, pts: pts)

        // 4) Cập nhật giao diện
        let z = zoomCur
        var uv: CGRect?
        if cfgMode == .dolly && tActive {
            uv = CGRect(x: (curBox.minX - win.minX) / win.width, y: (win.maxY - curBox.maxY) / win.height,
                        width: curBox.width / win.width, height: curBox.height / win.height)
        }
        let lost = tLost
        DispatchQueue.main.async { self.zoom = z; self.trackRect = uv; self.trackLost = lost }
    }

    // Ghép phép biến đổi: dời tâm cửa sổ về gốc, xoay, phóng to, đưa về giữa khung xuất
    private func compose(_ src: CIImage, _ W: CGFloat, _ H: CGFloat, _ p: Params, _ ow: CGFloat, _ oh: CGFloat) -> CIImage {
        var img = src.transformed(by: CGAffineTransform(translationX: -p.cx * W, y: -p.cy * H))
        if p.roll != 0 { img = img.transformed(by: CGAffineTransform(rotationAngle: p.roll)) }
        let s = ow / (p.w * W)
        img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        img = img.transformed(by: CGAffineTransform(translationX: ow / 2, y: oh / 2))
        return img.cropped(to: CGRect(x: 0, y: 0, width: ow, height: oh))
    }

    // Chạy Vision theo dõi vật thể trên ảnh thu nhỏ
    private func runTracking(_ src: CIImage, _ W: CGFloat, _ H: CGFloat) {
        let sw = 640, sh = Int(640 * H / W)
        if smallBuf == nil || CVPixelBufferGetHeight(smallBuf!) != sh {
            CVPixelBufferCreate(nil, sw, sh, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &smallBuf)
        }
        guard let sb = smallBuf, let req = request else { return }
        ciContext.render(src.transformed(by: CGAffineTransform(scaleX: CGFloat(sw) / W, y: CGFloat(sh) / H)), to: sb)

        var ok = false
        if (try? seqHandler.perform([req], on: sb, orientation: .up)) != nil,
           let obs = req.results?.first as? VNDetectedObjectObservation,
           obs.confidence > (tLost ? 0.5 : 0.25) {
            ok = true
            tLost = false
            lastGood = obs
            req.inputObservation = obs
            let bb = obs.boundingBox
            curBox = bb
            sRel += (sqrt(bb.width * bb.height) / size0 - sRel) * 0.4
            subj.x += (bb.midX - subj.x) * 0.5
            subj.y += (bb.midY - subj.y) * 0.5
        }
        if !ok {
            // Mất dấu: giữ nguyên zoom, thử tìm lại quanh vị trí cuối
            tLost = true
            if let lg = lastGood {
                let nr = VNTrackObjectRequest(detectedObjectObservation: lg)
                nr.trackingLevel = .accurate
                request = nr
            }
        }
    }

    // ===== Hiển thị =====
    private func display(_ pb: CVPixelBuffer, pts: CMTime) {
        guard let layer = displayLayer else { return }
        var fmt: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
        guard let f = fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: f, sampleTiming: &timing, sampleBufferOut: &sb)
        guard let s = sb else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(s)
    }

    // ===== Chụp ảnh (độ phân giải gốc) =====
    func takePhoto() {
        queue.async {
            guard let pb = self.lastRaw, let p = self.lastParams else { return }
            let W = CGFloat(CVPixelBufferGetWidth(pb)), H = CGFloat(CVPixelBufferGetHeight(pb))
            let img = self.compose(CIImage(cvPixelBuffer: pb), W, H, p, W, H)
            guard let data = self.ciContext.jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:]) else { return }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
                guard st == .authorized || st == .limited else { self.toast("Photo library access denied"); return }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
                }) { ok, _ in self.toast(ok ? "Photo saved" : "Could not save photo") }
            }
        }
    }

    // ===== Ghi video =====
    private func startRecording() {
        isRecording = true; recSeconds = 0
        recTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.recSeconds += 1 }
        DispatchQueue.global(qos: .userInitiated).async {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("dolly-\(Int(Date().timeIntervalSince1970)).mov")
            try? FileManager.default.removeItem(at: url)
            guard let w = try? AVAssetWriter(url: url, fileType: .mov) else {
                DispatchQueue.main.async { self.isRecording = false; self.recTimer?.invalidate() }
                return
            }
            let vs: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: self.outW, AVVideoHeightKey: self.outH,
                                     AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000]]
            let vi = AVAssetWriterInput(mediaType: .video, outputSettings: vs)
            vi.expectsMediaDataInRealTime = true
            let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: self.outW, kCVPixelBufferHeightKey as String: self.outH])
            w.add(vi)
            var ai: AVAssetWriterInput?
            if let ao = self.audioOut, let st = ao.recommendedAudioSettingsForAssetWriter(writingTo: .mov) {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: st)
                a.expectsMediaDataInRealTime = true
                if w.canAdd(a) { w.add(a); ai = a }
            }
            w.startWriting()
            self.recLock.lock()
            self.writer = w; self.vIn = vi; self.aIn = ai; self.adaptor = ad
            self.sessionStarted = false; self.recording = true
            self.recLock.unlock()
        }
    }

    private func record(_ pb: CVPixelBuffer, pts: CMTime) {
        recLock.lock(); defer { recLock.unlock() }
        guard recording, let w = writer, let vi = vIn, let ad = adaptor, w.status == .writing else { return }
        if !sessionStarted { w.startSession(atSourceTime: pts); sessionStarted = true; startPTS = pts }
        if vi.isReadyForMoreMediaData { ad.append(pb, withPresentationTime: pts) }
    }

    private func appendAudio(_ sb: CMSampleBuffer) {
        recLock.lock(); defer { recLock.unlock() }
        guard recording, sessionStarted, let ai = aIn, writer?.status == .writing else { return }
        if CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sb), startPTS) < 0 { return }
        if ai.isReadyForMoreMediaData { ai.append(sb) }
    }

    private func stopRecording() {
        recTimer?.invalidate(); recTimer = nil
        isRecording = false
        recLock.lock()
        let w = writer, vi = vIn, ai = aIn, started = sessionStarted
        recording = false; writer = nil; vIn = nil; aIn = nil; adaptor = nil
        recLock.unlock()
        guard let wr = w else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            vi?.markAsFinished(); ai?.markAsFinished()
            if !started { wr.cancelWriting(); return }
            let url = wr.outputURL
            wr.finishWriting { self.saveVideo(url) }
        }
    }

    private func saveVideo(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
            guard st == .authorized || st == .limited else { self.toast("Photo library access denied"); return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, _ in self.toast(ok ? "Video saved" : "Could not save video") }
        }
    }

    // ===== Tiện ích =====
    private func makePool(_ w: Int, _ h: Int) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                    kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        return pool
    }

    func toast(_ s: String) {
        DispatchQueue.main.async {
            self.message = s
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if self.message == s { self.message = nil } }
        }
    }
}
