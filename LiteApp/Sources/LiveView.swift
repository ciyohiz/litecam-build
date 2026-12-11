import SwiftUI
import AVFoundation
import UIKit

/// 实时页：进页面就自动连记录仪、连上了才自动播放；只有一个全屏按钮
struct LiveView: View {
    @EnvironmentObject var device: DeviceModel
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var rtsp = RTSPClient()
    @State private var fullscreen = false
    @State private var rotated = false      // 系统不给转屏时，直接把画面转 90°
    @State private var isActive = true

    var body: some View {
        Group {
            if fullscreen {
                fullscreenBody
            } else {
                normal
            }
        }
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
            video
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

    // MARK: - 全屏

    private var fullscreenBody: some View {
        GeometryReader { geo in
            Group {
                if rotated {
                    video
                        .frame(width: geo.size.height, height: geo.size.width)
                        .rotationEffect(.degrees(90))
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    video
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Color.black)
            .contentShape(Rectangle())
            .onTapGesture { exitFullscreen() }
        }
        .ignoresSafeArea()
    }

    // MARK: - 画面

    private var video: some View {
        ZStack {
            Color.black
            DisplayLayerView(display: rtsp.layer)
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if fullscreen && !Orientation.isLandscapeNow {
                // 系统没给转（被方向锁或 VC 拒绝），直接把画面转 90°
                rotated = true
            }
        }
    }

    private func exitFullscreen() {
        fullscreen = false
        rotated = false
        Orientation.request(.portrait)
    }
}

/// 把 AVSampleBufferDisplayLayer 挂到 UIView 上
struct DisplayLayerView: UIViewRepresentable {
    let display: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> DisplayHost {
        let v = DisplayHost()
        v.attach(display)
        return v
    }

    func updateUIView(_ uiView: DisplayHost, context: Context) {
        uiView.attach(display)
    }
}

final class DisplayHost: UIView {
    private weak var current: AVSampleBufferDisplayLayer?

    func attach(_ l: AVSampleBufferDisplayLayer) {
        guard current !== l else { return }
        current?.removeFromSuperlayer()
        l.videoGravity = .resizeAspect
        layer.addSublayer(l)
        current = l
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        current?.frame = bounds
        CATransaction.commit()
    }
}
