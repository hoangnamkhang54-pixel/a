import SwiftUI
import AVFoundation

// View hiển thị khung hình đã xử lý bằng AVSampleBufferDisplayLayer
final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var dl: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

struct PreviewView: UIViewRepresentable {
    let engine: CameraEngine
    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.backgroundColor = .black
        v.dl.videoGravity = .resizeAspect
        engine.displayLayer = v.dl
        return v
    }
    func updateUIView(_ uiView: PreviewUIView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var e = CameraEngine()
    @State private var drag: CGRect?
    @State private var showSettings = false

    // Vùng hiển thị video (tỉ lệ 16:9, căn giữa)
    private func videoRect(_ s: CGSize) -> CGRect {
        let w = min(s.width, s.height * 16 / 9), h = w * 9 / 16
        return CGRect(x: (s.width - w) / 2, y: (s.height - h) / 2, width: w, height: h)
    }

    private func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let vr = videoRect(size)
            ZStack {
                Color.black
                PreviewView(engine: e)

                // Lớp nhận thao tác kéo để chọn vật thể
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard e.mode == .dolly else { return }
                            if drag == nil { e.clearSubject() }
                            drag = rect(v.startLocation, v.location)
                        }
                        .onEnded { v in
                            guard e.mode == .dolly else { return }
                            let r = rect(v.startLocation, v.location)
                            drag = nil
                            guard r.width >= 24, r.height >= 24 else { return }
                            let u0 = max(0, min(1, (r.minX - vr.minX) / vr.width))
                            let u1 = max(0, min(1, (r.maxX - vr.minX) / vr.width))
                            let v0 = max(0, min(1, (r.minY - vr.minY) / vr.height))
                            let v1 = max(0, min(1, (r.maxY - vr.minY) / vr.height))
                            e.select(uv: CGRect(x: u0, y: v0, width: u1 - u0, height: v1 - v0))
                        })

                // Khung chọn / khung theo dõi
                if let d = drag {
                    Rectangle().stroke(Color.white, lineWidth: 2)
                        .frame(width: d.width, height: d.height)
                        .position(x: d.midX, y: d.midY).allowsHitTesting(false)
                } else if e.mode == .dolly, let t = e.trackRect {
                    Rectangle()
                        .stroke(e.trackLost ? Color.red : Color.white, style: StrokeStyle(lineWidth: 2, dash: e.trackLost ? [6] : []))
                        .frame(width: t.width * vr.width, height: t.height * vr.height)
                        .position(x: vr.minX + t.midX * vr.width, y: vr.minY + t.midY * vr.height)
                        .allowsHitTesting(false)
                }

                controls
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear { e.start() }
    }

    private var hint: String {
        guard e.mode == .dolly else { return "" }
        if drag != nil { return "" }
        if !e.hasSubject { return "Drag a box around the subject" }
        if e.trackLost { return "Subject lost, point the camera back at it" }
        return e.dir == .backward ? "Move backward: the camera zooms in" : "Move forward: the camera zooms out"
    }

    private func chip(_ s: String) -> some View {
        Text(s).font(.system(size: 14).monospacedDigit()).padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.black.opacity(0.5)).clipShape(Capsule())
    }

    private func pill(_ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 14)).foregroundColor(on ? .black : .white)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(on ? Color.white : Color.black.opacity(0.5)).clipShape(Capsule())
        }
    }

    private var controls: some View {
        ZStack {
            VStack {
                ZStack(alignment: .top) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 8) {
                            chip(String(format: "%.2f×", e.zoom))
                            Button { showSettings.toggle() } label: {
                                Image(systemName: "gearshape.fill").font(.system(size: 18)).frame(width: 40, height: 40)
                                    .background(Color.black.opacity(0.5)).clipShape(Circle())
                            }
                            if showSettings { settings }
                        }
                        Spacer()
                    }
                    if e.isRecording { chip(String(format: "● %02d:%02d", e.recSeconds / 60, e.recSeconds % 60)).foregroundColor(.red) }
                }
                Spacer()
                if !hint.isEmpty {
                    Text(hint).font(.system(size: 14)).shadow(radius: 3).padding(.bottom, 6)
                }
                if e.mode == .dolly {
                    HStack(spacing: 8) {
                        pill("Backward", e.dir == .backward) { e.dir = .backward }
                        pill("Forward", e.dir == .forward) { e.dir = .forward }
                    }
                }
                HStack(spacing: 8) {
                    pill("Video", e.mode == .video) { e.mode = .video }
                    pill("Picture", e.mode == .photo) { e.mode = .photo }
                    pill("Dolly Zoom", e.mode == .dolly) { e.mode = .dolly }
                }
            }
            .padding(.horizontal, 56).padding(.vertical, 16)

            // Nút chụp / quay nằm bên phải
            HStack {
                if e.mode != .dolly {
                    VStack {
                        Spacer()
                        Slider(value: $e.manualZoom, in: 1...e.zMax).frame(width: 180)
                            .padding(.bottom, 60)
                    }.padding(.leading, 56)
                }
                Spacer()
                Button {
                    if e.mode == .photo { e.takePhoto() } else { e.toggleRecord() }
                } label: {
                    ZStack {
                        Circle().stroke(Color.white, lineWidth: 4).frame(width: 68, height: 68)
                        RoundedRectangle(cornerRadius: e.isRecording ? 6 : 27)
                            .fill(e.mode == .photo ? Color.white : Color.red)
                            .frame(width: e.isRecording ? 28 : 54, height: e.isRecording ? 28 : 54)
                    }
                }
                .padding(.trailing, 56)
            }

            if let m = e.message {
                Text(m).font(.system(size: 14)).padding(12)
                    .background(Color.black.opacity(0.7)).clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Stabilization crop", isOn: $e.useStab)
            Toggle("Gimbal simulation", isOn: $e.useGimbal)
            Text("Max zoom: \(String(format: "%.1f", e.zMax))×").font(.system(size: 14))
            Slider(value: $e.zMax, in: 2...10, step: 0.5)
        }
        .font(.system(size: 14)).padding(14).frame(width: 260)
        .background(Color.black.opacity(0.75)).clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
