import SwiftUI
import AVFoundation
import UIKit

/// 实时页：进页面就自动连记录仪、连上了才自动播放；只有一个全屏按钮
struct LiveView: View {
    @EnvironmentObject var device: DeviceModel
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var rtsp = RTSPClient()
    @State private var fullscreen = false
    @State private var rotated = false      // 系统不转时，由画面层自己旋转 90°
    @State private var isActive = true

    var body: some View {
        ZStack {
            if fullscreen {
                Color.black.ignoresSafeArea()
                videoCanvas
                    .ignoresSafeArea()
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            exitFullscreen()
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 46, height: 46)
                                .background(Color.black.opacity(0.45))
                                .clipShape(Circle())
                        }
                        .padding(.trailing, rotated ? 24 : 18)
                        .padding(.bottom, 18)
                    }
                }
                .ignoresSafeArea()
            } else {
                normal
            }
        }
        .statusBarHidden(fullscreen)
        .task { await keepAliveLoop() }
        .onChange(of: scenePhase) { phase in
            isActive = (phase == .active)
        }
        .onDisappear {
            rtsp.stop()
            if fullscreen { exitFullscreen() }
        }
    }

    // MARK: - 普通布局

    private var normal: some View {
        VStack(spacing: 10) {
            videoCanvas
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .cornerRadius(10)
                .padding(.horizontal, 10)

            HStack(spacing: 8) {
                Circle()
                    .fill(rtsp.fps > 0 ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(stateText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                Spacer()
                Button {
                    enterFullscreen()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 34)
                }
                .buttonStyle(.bordered)
                .disabled(rtsp.fps == 0)
            }
            .padding(.horizontal, 14)

            Spacer(minLength: 0)
        }
        .padding(.top, 8)
    }

    private var videoCanvas: some View {
        ZStack {
            Color.black
            DisplayLayerView(display: rtsp.layer, rotate90: rotated)
            if rtsp.fps == 0 {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(rtsp.status)
                        .foregroundColor(.white.opacity(0.85))
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
        }
    }

    private var stateText: String {
        if rtsp.fps > 0 {
            return "\(device.host) · \(rtsp.videoInfo) · \(rtsp.fps)fps"
        }
        if !device.connected {
            return "未连接记录仪，请先连上 70mai_xxx 热点"
        }
        return rtsp.status
    }

    // MARK: - 自动连接 / 自动播放

    /// 每 3 秒巡一次：没连上就重试连接，连上但没在播就起播
    private func keepAliveLoop() async {
        while !Task.isCancelled {
            if isActive && !rtsp.running {
                if !device.connected {
                    await device.connect()
                }
                if device.connected && !rtsp.running {
                    device.append("自动起播 \(device.host)")
                    rtsp.start(host: device.host)
                }
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    private func enterFullscreen() {
        rotated = false
        fullscreen = true
        Orientation.request(.landscapeRight)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { settleOrientation() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { settleOrientation() }
    }

    /// 系统真转了就把画面交回系统，没转就自己转 90°
    private func settleOrientation() {
        guard fullscreen else { return }
        let land = Orientation.isLandscapeNow
        let want = !land
        if rotated != want { rotated = want }
    }

    private func exitFullscreen() {
        fullscreen = false
        rotated = false
        Orientation.request(.portrait)
    }
}

/// 把 AVSampleBufferDisplayLayer 挂到 UIView 上，必要时由这一层自己旋转
struct DisplayLayerView: UIViewRepresentable {
    let display: AVSampleBufferDisplayLayer
    var rotate90: Bool = false

    func makeUIView(context: Context) -> DisplayHost {
        let v = DisplayHost()
        v.attach(display)
        v.rotate90 = rotate90
        return v
    }

    func updateUIView(_ uiView: DisplayHost, context: Context) {
        uiView.attach(display)
        uiView.rotate90 = rotate90
    }
}

final class DisplayHost: UIView {
    private weak var current: AVSampleBufferDisplayLayer?

    var rotate90 = false {
        didSet { if oldValue != rotate90 { setNeedsLayout() } }
    }

    func attach(_ l: AVSampleBufferDisplayLayer) {
        let sameLayer = (current === l)
        if !sameLayer {
            current?.removeFromSuperlayer()
            current = l
        }
        // 之前被别的宿主抢走过（例如全屏覆盖层），这里必须重新挂回来
        if l.superlayer !== layer {
            l.removeFromSuperlayer()
            l.videoGravity = .resizeAspect
            layer.addSublayer(l)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let l = current else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if rotate90 {
            l.transform = CATransform3DMakeRotation(.pi / 2, 0, 0, 1)
            l.bounds = CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
        } else {
            l.transform = CATransform3DIdentity
            l.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        }
        l.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }
}
