import Foundation
import UIKit

/// 抓拍模式：反复调用 photo.cgi 取一张新照片，用于没有可用 RTSP 的机型
final class SnapshotStreamer: ObservableObject {
    @Published var image: UIImage?
    @Published var running = false
    @Published var status = "未开始"
    @Published var fps = 0.0
    @Published var resText = "-"
    @Published var log: [String] = []

    private var task: Task<Void, Never>?
    private var frames = 0
    private var mark = Date()

    /// 只拍一张（抓拍页的「拍一张」）
    func once(host: String) {
        stop()
        running = true
        status = "拍照中…"
        note("抓拍 \(host)")
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let (img, path) = try await Self.capture(host: host)
                await MainActor.run {
                    self.image = img
                    self.resText = "\(Int(img.size.width))x\(Int(img.size.height))"
                    self.status = "已拍 \(path)"
                    self.running = false
                    self.note("抓拍成功 \(self.resText) \(path)")
                }
            } catch {
                await MainActor.run {
                    self.status = "抓拍失败：\(error.localizedDescription)"
                    self.running = false
                    self.note("抓拍失败 \(error.localizedDescription)")
                }
            }
        }
    }

    func start(host: String, interval: Double = 1.0) {
        stop()
        running = true
        status = "抓拍中…"
        note("抓拍 \(host) 间隔 \(interval)s")
        task = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let t0 = Date()
                do {
                    let (img, path) = try await Self.capture(host: host)
                    await MainActor.run {
                        self.image = img
                        self.resText = "\(Int(img.size.width))x\(Int(img.size.height))"
                        self.frames += 1
                        self.status = "抓拍中 · \(path)"
                        let now = Date()
                        if now.timeIntervalSince(self.mark) >= 2 {
                            self.fps = Double(self.frames) / now.timeIntervalSince(self.mark)
                            self.frames = 0
                            self.mark = now
                        }
                    }
                } catch {
                    await MainActor.run { self.status = "抓拍失败：\(error.localizedDescription)" }
                }
                let cost = Date().timeIntervalSince(t0)
                let wait = max(0.05, interval - cost)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        running = false
        if image != nil { status = "已停止" }
    }

    private static func capture(host: String) async throws -> (UIImage, String) {
        let c = DeviceClient(host: host, connectKey: "", signEnabled: false)
        let json = try await c.request("photo.cgi", [], sign: false, timeout: 8)
        let inner = DeviceClient.value(json, ["Result"]) ?? json
        guard let path = DeviceClient.stringValue(inner, ["default_path", "path"]), !path.isEmpty else {
            throw DeviceError(message: "设备没返回图片路径")
        }
        guard let url = URL(string: "http://\(host)\(path)") else {
            throw DeviceError(message: "图片地址无效")
        }
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw DeviceError(message: "图片 HTTP 错误")
        }
        guard let img = UIImage(data: data) else {
            throw DeviceError(message: "图片解码失败 \(data.count)B")
        }
        return (img, (path as NSString).lastPathComponent)
    }

    private func note(_ s: String) {
        log.append(s)
        if log.count > 40 { log.removeFirst(log.count - 40) }
    }
}
