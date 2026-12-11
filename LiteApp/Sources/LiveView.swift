import SwiftUI
import AVFoundation
import UIKit

/// 实时页：抓拍 / 实时（流畅=子码流 RTSP，高清=2K 抓拍连拍）
struct LiveView: View {
    @EnvironmentObject var device: DeviceModel
    @StateObject private var rtsp = RTSPClient()
    @StateObject private var snap = SnapshotStreamer()
    @State private var mode = 0            // 0 = 抓拍，1 = 实时
    @State private var quality = 0         // 0 = 流畅，1 = 高清
    @State private var showLog = false

    private var active: Bool {
        if mode == 0 { return snap.running }
        return quality == 0 ? rtsp.running : snap.running
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if mode == 1 && quality == 0 {
                    DisplayLayerView(display: rtsp.layer)
                } else if let img = snap.image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                }
                if !hasPicture {
                    VStack(spacing: 10) {
                        if active {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "video.slash")
                                .font(.system(size: 40))
                                .foregroundColor(.gray)
                        }
                        Text(statusText)
                            .foregroundColor(.white.opacity(0.85))
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity)

            VStack(spacing: 10) {
                Picker("", selection: $mode) {
                    Text("抓拍").tag(0)
                    Text("实时").tag(1)
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { _ in
                    stopAll()
                    if mode == 1 { start() }
                }

                if mode == 1 {
                    HStack(spacing: 10) {
                        qualityButton("流畅", 0, systemImage: "hare")
                        qualityButton("高清", 1, systemImage: "4k.tv")
                    }
                }

                HStack(spacing: 10) {
                    Text(device.host).font(.caption)
                    Spacer()
                    if mode == 1 && quality == 0 {
                        Text(rtsp.activePath).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        Text(rtsp.videoInfo).font(.caption2).foregroundColor(.secondary)
                        if rtsp.fps > 0 {
                            Text("\(rtsp.fps)fps").font(.caption2).foregroundColor(.green)
                        }
                    } else {
                        Text(snap.status).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        if snap.resText != "-" {
                            Text(snap.resText).font(.caption2).foregroundColor(.secondary)
                        }
                        if snap.fps > 0 {
                            Text(String(format: "%.1f 张/秒", snap.fps)).font(.caption2).foregroundColor(.green)
                        }
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        start()
                    } label: {
                        Label(mode == 0 ? "拍一张" : "开始", systemImage: mode == 0 ? "camera.fill" : "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(active)

                    Button {
                        stopAll()
                    } label: {
                        Label("停止", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!active)
                }

                if mode == 1, quality == 0, let err = rtsp.errorText {
                    Text(err).font(.footnote).foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text(hintText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if showLogEnabled {
                    DisclosureGroup(isExpanded: $showLog) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(currentLog.suffix(12).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Button {
                                UIPasteboard.general.string = currentLog.joined(separator: "\n")
                            } label: {
                                Label("复制日志", systemImage: "doc.on.doc").font(.footnote)
                            }
                            .buttonStyle(.bordered)
                            .padding(.top, 4)
                        }
                    } label: {
                        Text(logTitle).font(.footnote)
                    }
                }
            }
            .padding()
        }
        .onAppear {
            if mode == 1 { start() }
        }
        .onDisappear { stopAll() }
    }

    @ViewBuilder
    private func qualityButton(_ title: String, _ value: Int, systemImage: String) -> some View {
        if quality == value {
            Button {
                select(value)
            } label: {
                qualityLabel(title, systemImage: systemImage)
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button {
                select(value)
            } label: {
                qualityLabel(title, systemImage: systemImage)
            }
            .buttonStyle(.bordered)
        }
    }

    private func qualityLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity)
    }

    private func select(_ value: Int) {
        guard quality != value else { return }
        quality = value
        stopAll()
        start()
    }

    private var showLogEnabled: Bool {
        mode == 1
    }

    private var currentLog: [String] {
        (mode == 1 && quality == 0) ? rtsp.log : snap.log
    }

    private var logTitle: String {
        (mode == 1 && quality == 0) ? "RTSP 日志" : "抓拍日志"
    }

    private var hintText: String {
        if mode == 0 {
            return "抓拍：点「拍一张」向记录仪要一张 2K 原图（2560×1440），适合快速确认现场。"
        }
        if quality == 0 {
            return "流畅：RTSP 子码流 854×480 实时画面；设备每次注册只放行约 7 秒，App 每 3 秒重新注册续流。"
        }
        return "高清：这台固件的 RTSP 只开了一条 854×480 子码流（/liveRTSP/av* 全 454），主码流没有 RTSP 口，所以用 2K 原图连拍代替，约 1 张/秒。"
    }

    private var statusText: String {
        if mode == 1 && quality == 0 { return rtsp.status }
        return snap.status
    }

    private var hasPicture: Bool {
        if mode == 1 && quality == 0 { return rtsp.fps > 0 }
        return snap.image != nil
    }

    private func start() {
        guard device.connected else { return }
        if mode == 0 {
            device.append("抓拍 \(device.host)")
            snap.once(host: device.host)
            return
        }
        if quality == 0 {
            device.append("RTSP 连接 \(device.host)")
            rtsp.start(host: device.host)
        } else {
            device.append("高清抓拍连拍 \(device.host)")
            snap.start(host: device.host, interval: 0.4)
        }
    }

    private func stopAll() {
        snap.stop()
        rtsp.stop()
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
