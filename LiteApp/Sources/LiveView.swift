import SwiftUI
import AVFoundation
import UIKit

/// 实时页：进页面就自动连记录仪、自动播放；只有一个全屏按钮
struct LiveView: View {
    @EnvironmentObject var device: DeviceModel
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var rtsp = RTSPClient()
    @State private var fullscreen = false

    var body: some View {
        Group {
            if fullscreen {
                video
                    .ignoresSafeArea()
                    .onTapGesture { exitFullscreen() }
            } else {
                normal
            }
        }
        .onAppear { autostart() }
        .onDisappear { rtsp.stop() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { autostart() }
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
        if !device.connected && rtsp.status.contains("失败") {
            return "未连接记录仪，请先连上 70mai_xxx 热点"
        }
        return rtsp.status
    }

    // MARK: - 自动播放

    private func autostart() {
        guard scenePhase == .active else { return }
        guard !rtsp.running, !fullscreen else { return }
        device.append("自动连接 \(device.host)")
        Task {
            await device.connect()
            guard !rtsp.running else { return }
            rtsp.start(host: device.host)
        }
    }

    private func enterFullscreen() {
        fullscreen = true
        Orientation.toLandscape()
    }

    private func exitFullscreen() {
        fullscreen = false
        Orientation.toPortrait()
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
