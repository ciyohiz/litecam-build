import Foundation
import UIKit
import SwiftUI
import AVFoundation

// MARK: - 文件模型

struct RecFile: Identifiable, Hashable {
    let id = UUID()
    var name: String
    var dir: String
    var size: Int64
    var durationSec: Double
    var detail: String
    var isPhoto: Bool
    var startDate: Date?

    init?(dict: [String: Any], isPhoto: Bool) {
        func str(_ keys: [String]) -> String? {
            let lower = keys.map { $0.lowercased() }
            for (k, v) in dict where lower.contains(k.lowercased()) {
                if let s = v as? String { return s }
                if let n = v as? NSNumber { return n.stringValue }
            }
            return nil
        }
        guard let n = str(["name"]), !n.isEmpty else { return nil }
        name = n
        dir = str(["path"]) ?? ""
        size = Int64(str(["size"]) ?? "0") ?? 0
        // duration 单位是厘秒（18000 = 180 秒）
        durationSec = (Double(str(["duration"]) ?? "0") ?? 0) / 100.0
        let w = str(["width"]) ?? ""
        let h = str(["height"]) ?? ""
        let codec = (str(["videoencode"]) ?? "").uppercased()
        let fps = str(["fps"]).map { "\($0)fps" } ?? ""
        let dim = (w.isEmpty || h.isEmpty) ? "" : "\(w)x\(h)"
        detail = [dim, codec, fps].filter { !$0.isEmpty }.joined(separator: " · ")
        self.isPhoto = isPhoto
        startDate = RecFile.parseStart(n)
        if isPhoto { durationSec = 0 }
    }

    private static func parseStart(_ name: String) -> Date? {
        let parts = name.components(separatedBy: "-")
        guard parts.count >= 2 else { return nil }
        var datePart = parts[0]
        while let f = datePart.first, !f.isNumber { datePart.removeFirst() }
        let timePart = parts[1]
        guard datePart.count == 8, timePart.count >= 6 else { return nil }
        var c = DateComponents()
        c.year = Int(datePart.prefix(4))
        c.month = Int(datePart.dropFirst(4).prefix(2))
        c.day = Int(datePart.dropFirst(6).prefix(2))
        c.hour = Int(timePart.prefix(2))
        c.minute = Int(timePart.dropFirst(2).prefix(2))
        c.second = Int(timePart.dropFirst(4).prefix(2))
        guard let y = c.year, let mo = c.month, let d = c.day,
              let h = c.hour, let mi = c.minute, let s = c.second else { return nil }
        c.year = y; c.month = mo; c.day = d; c.hour = h; c.minute = mi; c.second = s
        c.timeZone = TimeZone.current
        return Calendar(identifier: .gregorian).date(from: c)
    }

    var sizeText: String {
        guard size > 0 else { return "-" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: size)
    }

    var durationText: String {
        guard durationSec > 0 else { return "" }
        let s = Int(durationSec)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// NO20261211-120740-001345F → 12/11 12:07
    var timeText: String {
        let parts = name.components(separatedBy: "-")
        guard parts.count >= 2, parts[1].count >= 4 else { return name }
        let t = parts[1]
        return "\(t.prefix(2)):\(t.dropFirst(2).prefix(2))"
    }

    var dayKey: String {
        guard let d = startDate else { return "-" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    /// 当天零点起的秒数
    var secondsOfDay: Double {
        guard let d = startDate else { return 0 }
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: d)
        let h = c.hour ?? 0
        let m = c.minute ?? 0
        let s = c.second ?? 0
        return Double(h * 3600 + m * 60 + s)
    }

    var endSecondsOfDay: Double { secondsOfDay + durationSec }

    func url(host: String) -> URL? {
        var p = dir
        if !p.hasPrefix("/") { p = "/" + p }
        if !p.hasSuffix("/") { p += "/" }
        return URL(string: "http://\(host)\(p)\(name)")
    }

    /// delete.cgi 要的是不带前导斜杠的目录
    var dirParam: String {
        dir.hasPrefix("/") ? String(dir.dropFirst()) : dir
    }
}

// MARK: - 数据层

@MainActor
final class GalleryModel: ObservableObject {
    @Published var videos: [RecFile] = []
    @Published var photos: [RecFile] = []
    @Published var loading = false
    @Published var errorText: String?
    @Published var sdState = "-"

    private func client(host: String) -> DeviceClient {
        DeviceClient(host: host, connectKey: "", signEnabled: false)
    }

    func load(kind: Int, host: String) async {
        loading = true
        errorText = nil
        defer { loading = false }

        do {
            let sd = try await client(host: host).requestReply("getsdstate.cgi", [], sign: false)
            let inner = DeviceClient.value(sd.json, ["Result"]) ?? sd.json
            sdState = DeviceClient.stringValue(inner, ["sdstate"]) ?? "-"
        } catch {
            sdState = "-"
        }
        if sdState == "SDNONE" || sdState == "SDNEEDINSERT" {
            videos = []
            photos = []
            errorText = "记录仪没检测到存储卡（\(sdState)）"
            return
        }

        let types = kind == 0 ? ["0"] : ["3", "1", "2"]
        do {
            var list: [RecFile] = []
            for t in types {
                let rep = try await client(host: host)
                    .requestReply("getfilelist.cgi",
                                  [("start", "0"), ("end", "9999"), ("type", t)],
                                  sign: false, timeout: 30)
                let l = parse(rep.json, isPhoto: kind != 0)
                    .sorted { ($0.startDate ?? .distantPast) > ($1.startDate ?? .distantPast) }
                if !l.isEmpty { list = l; break }
            }
            if kind == 0 { videos = list } else { photos = list }
            if list.isEmpty { errorText = "设备返回 0 条" }
        } catch {
            errorText = "读取失败：\(error.localizedDescription)"
        }
    }

    /// 返回成功删除的条数
    func delete(_ files: [RecFile], host: String) async -> Int {
        var ok = 0
        for f in files {
            do {
                let rep = try await client(host: host)
                    .requestReply("delete.cgi",
                                  [("path", f.dirParam), ("name", f.name)],
                                  sign: false, timeout: 10)
                let inner = DeviceClient.value(rep.json, ["ResultCode"]) ?? rep.json
                let code = DeviceClient.stringValue(inner, ["ResultCode"]) ?? "?"
                if code == "0" { ok += 1 }
            } catch {
                continue
            }
        }
        return ok
    }

    private func parse(_ json: Any, isPhoto: Bool) -> [RecFile] {
        if let arr = json as? [[String: Any]] {
            var out: [RecFile] = []
            for d in arr { out += parse(d, isPhoto: isPhoto) }
            return out
        }
        guard let dict = json as? [String: Any] else { return [] }
        let inner = DeviceClient.value(dict, ["Result"]) ?? dict
        if let arr = inner as? [[String: Any]] {
            let direct = arr.compactMap { RecFile(dict: $0, isPhoto: isPhoto) }
            if !direct.isEmpty { return direct }
            var out: [RecFile] = []
            for d in arr { out += parse(d, isPhoto: isPhoto) }
            return out
        }
        if let d = inner as? [String: Any] {
            for (_, v) in d {
                if let arr = v as? [[String: Any]] {
                    let direct = arr.compactMap { RecFile(dict: $0, isPhoto: isPhoto) }
                    if !direct.isEmpty { return direct }
                }
            }
        }
        return []
    }
}

// MARK: - 缩略图

@MainActor
final class ThumbStore: ObservableObject {
    @Published private(set) var images: [String: UIImage] = [:]
    private var inFlight = Set<String>()
    private let gate = ThumbGate(limit: 2)

    func clear() {
        images.removeAll()
        inFlight.removeAll()
    }

    func request(_ f: RecFile, host: String) {
        guard images[f.name] == nil, !inFlight.contains(f.name),
              let url = f.url(host: host) else { return }
        inFlight.insert(f.name)
        let key = f.name
        let isPhoto = f.isPhoto
        Task {
            await gate.acquire()
            let img = isPhoto ? await Self.photoThumb(url) : await Self.videoThumb(url)
            await gate.release()
            inFlight.remove(key)
            if let img { images[key] = img }
        }
    }

    private static func photoThumb(_ url: URL) async -> UIImage? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let img = UIImage(data: data) else { return nil }
        return img.preparingThumbnail(of: CGSize(width: 480, height: 270))
    }

    private static func videoThumb(_ url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 480, height: 270)
        let tol = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        let t = CMTime(seconds: 2, preferredTimescale: 600)
        guard let result = try? await gen.image(at: t) else { return nil }
        return UIImage(cgImage: result.image)
    }
}

actor ThumbGate {
    private let limit: Int
    private var active = 0

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        while active >= limit {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        active += 1
    }

    func release() {
        active = max(0, active - 1)
    }
}

// MARK: - 分享

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
