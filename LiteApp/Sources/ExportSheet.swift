import SwiftUI
import AVFoundation
import UIKit

/// 按「秒」精确裁剪导出：只导出所选时间段，跨文件自动拼接成一段
struct ExportSheet: View {
    @EnvironmentObject var device: DeviceModel
    @Environment(\.dismiss) private var dismiss

    let files: [RecFile]
    let host: String
    let dayKey: String

    @State private var fromSec: Double
    @State private var toSec: Double
    @State private var editing: TimeField?
    @State private var busy = false
    @State private var progress: Double = 0
    @State private var stage = ""
    @State private var startedAt: Date?
    @State private var now = Date()
    @State private var shareItems: [URL] = []
    @State private var showShare = false
    @State private var errorText: String?

    enum TimeField: String, Identifiable {
        case from, to
        var id: String { rawValue }
        var title: String { self == .from ? "起始时间" : "截止时间" }
    }

    init(files: [RecFile], host: String, dayKey: String) {
        self.files = files
        self.host = host
        self.dayKey = dayKey
        let first = files.first?.secondsOfDay ?? 0
        let last = files.map { $0.endSecondsOfDay }.max() ?? 3600
        _fromSec = State(initialValue: first)
        _toSec = State(initialValue: max(last, first + 10))
    }

    private var rangeValid: Bool { toSec > fromSec + 1 }

    /// 需要读取的文件与在文件内的裁剪区间
    private var clips: [(file: RecFile, offset: Double, duration: Double)] {
        var out: [(RecFile, Double, Double)] = []
        for f in files {
            let s = max(fromSec, f.secondsOfDay)
            let e = min(toSec, f.endSecondsOfDay)
            guard e > s + 0.2 else { continue }
            out.append((f, s - f.secondsOfDay, e - s))
        }
        return out
    }

    private var outDuration: Double {
        clips.reduce(0) { $0 + $1.duration }
    }

    /// 兜底下载时的整段体积参考
    private var wholeBytes: Int64 {
        clips.reduce(0) { $0 + $1.file.size }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("日期", value: dayKey)
                    timeRow("起始", sec: fromSec) { editing = .from }
                    timeRow("截止", sec: toSec) { editing = .to }
                    if !rangeValid {
                        Text("截止时间必须晚于起始时间，按下「起始/截止」重新挑一下")
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                } header: {
                    Text("时间范围（精确到秒）")
                } footer: {
                    Text("点「起始」或「截止」像调闹钟一样滚动选择时/分/秒。")
                }

                Section {
                    LabeledContent("成片时长", value: durationText(outDuration))
                    LabeledContent("涉及文件", value: "\(clips.count) 个")
                    LabeledContent("整段合计", value: ByteCountFormatter.string(fromByteCount: wholeBytes, countStyle: .file))
                } footer: {
                    Text("默认直接从记录仪在线截取所选片段，只读需要的那几秒，不下载整段文件；设备不支持在线截取时会自动退回整段下载（体积见「整段合计」）。")
                }

                Section {
                    if busy {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: min(max(progress, 0), 1))
                            HStack {
                                Text(stage).font(.footnote).foregroundColor(.secondary)
                                Spacer()
                                Text("\(Int(min(max(progress, 0), 1) * 100))%")
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                            HStack(spacing: 6) {
                                Text(elapsedText)
                                Spacer()
                                if progress <= 0.001 {
                                    Text("正在读取/合成，进度会稍后跟上")
                                }
                            }
                            .font(.caption2)
                            .foregroundColor(.secondary.opacity(0.8))
                        }
                    }
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundColor(.red)
                    }
                    Button {
                        Task { await runExport() }
                    } label: {
                        HStack {
                            Spacer()
                            Text(busy ? "导出中 \(Int(min(max(progress, 0), 1) * 100))%" : "导出所选时间段")
                            Spacer()
                        }
                    }
                    .disabled(busy || clips.isEmpty || !rangeValid)
                }
            }
            .navigationTitle("导出视频")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(trailing: Button("关闭") { dismiss() })
            .sheet(isPresented: $showShare) {
                ShareSheet(items: shareItems)
            }
            .sheet(item: $editing) { field in
                TimeWheelSheet(title: field.title,
                               seconds: field == .from ? $fromSec : $toSec)
            }
            .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { t in
                now = t
            }
        }
    }

    private func timeRow(_ label: String, sec: Double, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label).foregroundColor(.primary)
                Spacer()
                Text(clock(sec))
                    .font(.system(.body, design: .monospaced))
                    .foregroundColor(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary.opacity(0.6))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var elapsedText: String {
        guard let s = startedAt else { return " " }
        return "已用 \(max(0, Int(now.timeIntervalSince(s)))) 秒"
    }

    private func clock(_ sec: Double) -> String {
        let s = Int(sec)
        return String(format: "%02d:%02d:%02d", (s / 3600) % 24, (s % 3600) / 60, s % 60)
    }

    private func durationText(_ sec: Double) -> String {
        let s = Int(sec.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func sizeText(of url: URL) -> String {
        let n = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    // MARK: - 导出流程

    private func runExport() async {
        busy = true
        errorText = nil
        shareItems = []
        progress = 0
        startedAt = Date()
        now = Date()
        let list = clips
        guard !list.isEmpty else { busy = false; return }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteCam-\(dayKey)-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            busy = false
            errorText = "没法建临时目录：\(error.localizedDescription)"
            return
        }
        let out = dir.appendingPathComponent("clip-\(dayKey)-\(Int(fromSec))-\(Int(toSec)).mp4")

        // 1) 在线截取：直接对记录仪的 HTTP 地址按 Range 读所选片段，不落地整段文件
        let remote = list.compactMap { c -> (url: URL, offset: Double, duration: Double)? in
            guard let u = c.file.url(host: host) else { return nil }
            return (u, c.offset, c.duration)
        }
        if remote.count == list.count {
            stage = "在线截取 \(durationText(outDuration))…"
            let ok = await ClipExporter.exportRemote(clips: remote, to: out) { p in
                self.progress = p
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: out.path))?[.size] as? Int64) ?? 0
            if ok, size > 0 {
                progress = 1
                stage = "完成 · " + sizeText(of: out)
                device.append("导出片段 \(clock(fromSec))-\(clock(toSec))（在线截取）")
                shareItems = [out]
                busy = false
                showShare = true
                return
            }
            device.append("在线截取不可用，改为下载整段")
        }

        // 2) 兜底：下载整段再本地裁剪拼接
        let totalBytes = max(1, wholeBytes)
        var doneBytes: Int64 = 0
        var localURLs: [String: URL] = [:]
        for (i, clip) in list.enumerated() {
            guard let u = clip.file.url(host: host) else { continue }
            stage = "下载 \(i + 1)/\(list.count) · \(clip.file.timeText)"
            let base = doneBytes
            let size = clip.file.size
            do {
                let dest = dir.appendingPathComponent(clip.file.name)
                let url = try await Downloader.shared.fetch(u, to: dest) { frac in
                    let cur = base + Int64(Double(size) * frac)
                    self.progress = min(0.6, 0.6 * Double(cur) / Double(totalBytes))
                }
                localURLs[clip.file.name] = url
            } catch {
                errorText = "\(clip.file.name) 下载失败：\(error.localizedDescription)"
            }
            doneBytes += size
            progress = min(0.6, 0.6 * Double(doneBytes) / Double(totalBytes))
        }

        guard !localURLs.isEmpty else {
            stage = "下载失败"
            busy = false
            return
        }

        stage = "合成 \(durationText(outDuration)) 片段"
        let inputs = list.compactMap { c -> (url: URL, offset: Double, duration: Double)? in
            guard let u = localURLs[c.file.name] else { return nil }
            return (url: u, offset: c.offset, duration: c.duration)
        }
        do {
            try await ClipExporter.export(clips: inputs, to: out) { p in
                self.progress = 0.6 + 0.4 * p
            }
            progress = 1
            stage = "完成 · " + sizeText(of: out)
            device.append("导出片段 \(clock(fromSec))-\(clock(toSec)) → \(out.lastPathComponent)")
            shareItems = [out]
            busy = false
            showShare = true
        } catch {
            stage = "合成失败"
            errorText = "合成失败：\(error.localizedDescription)"
            busy = false
            device.append("合成失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 带百分比的下载器

@MainActor
final class Downloader: NSObject, URLSessionDownloadDelegate {
    static let shared = Downloader()

    private var continuation: CheckedContinuation<URL, Error>?
    private var destination: URL?
    private var onProgress: ((Double) -> Void)?
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 900
        return URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
    }()

    func fetch(_ url: URL, to dest: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        destination = dest
        onProgress = progress
        return try await withCheckedThrowingContinuation { c in
            self.continuation = c
            self.session.downloadTask(with: url).resume()
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let frac = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in self.onProgress?(min(1, frac)) }
    }

    /// 必须在本回调返回前把系统临时文件搬走，否则 URLSession 会把它删掉
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let hoard = FileManager.default.temporaryDirectory
            .appendingPathComponent("litecam-\(UUID().uuidString).part")
        var moved: URL?
        var failure: Error?
        do {
            try? FileManager.default.removeItem(at: hoard)
            try FileManager.default.moveItem(at: location, to: hoard)
            moved = hoard
        } catch {
            failure = error
        }
        Task { @MainActor in
            if let failure {
                self.finish(.failure(failure))
                return
            }
            guard let hoard = moved, let dest = self.destination else {
                self.finish(.failure(NSError(domain: "LiteCam", code: -3,
                                             userInfo: [NSLocalizedDescriptionKey: "下载目标丢失"])))
                return
            }
            do {
                let folder = dest.deletingLastPathComponent()
                if !FileManager.default.fileExists(atPath: folder.path) {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: hoard, to: dest)
                self.finish(.success(dest))
            } catch {
                try? FileManager.default.removeItem(at: hoard)
                self.finish(.failure(error))
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in self.finish(.failure(error)) }
    }

    private func finish(_ r: Result<URL, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        destination = nil
        onProgress = nil
        c.resume(with: r)
    }
}

// MARK: - 合成与裁剪

enum ClipExporter {
    /// 在线截取：直接读远端地址，失败或 45 秒没进度就返回 false，让调用方退回下载
    static func exportRemote(clips: [(url: URL, offset: Double, duration: Double)],
                             to output: URL,
                             progress: @escaping (Double) -> Void) async -> Bool {
        do {
            let comp = try await compose(clips)
            try? FileManager.default.removeItem(at: output)
            guard let s = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
                return false
            }
            s.outputURL = output
            s.outputFileType = .mp4
            s.shouldOptimizeForNetworkUse = false
            return await run(s, stallLimit: 45, progress: progress)
        } catch {
            return false
        }
    }

    static func export(clips: [(url: URL, offset: Double, duration: Double)],
                       to output: URL,
                       progress: @escaping (Double) -> Void) async throws {
        let comp = try await compose(clips)
        try? FileManager.default.removeItem(at: output)

        // 优先直通（不重编码，快）；失败再重编码
        if let s = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) {
            s.outputURL = output
            s.outputFileType = .mp4
            s.shouldOptimizeForNetworkUse = false
            let ok = await run(s, stallLimit: 0, progress: progress)
            if ok, FileManager.default.fileExists(atPath: output.path) { return }
        }

        guard let re = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "LiteCam", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建导出会话"])
        }
        re.outputURL = output
        re.outputFileType = .mp4
        let ok = await run(re, stallLimit: 0, progress: progress)
        if !ok {
            throw re.error ?? NSError(domain: "LiteCam", code: -2,
                                      userInfo: [NSLocalizedDescriptionKey: "导出失败"])
        }
    }

    private static func compose(_ clips: [(url: URL, offset: Double, duration: Double)]) async throws -> AVMutableComposition {
        let comp = AVMutableComposition()
        // 只建一条视频轨 + 一条音频轨，各段按时间顺序接在同一轨上；
        // 每段各建一条轨会变并排图层，导出只剩第一段、后面全黑。
        let videoLane = comp.addMutableTrack(withMediaType: .video,
                                             preferredTrackID: kCMPersistentTrackID_Invalid)
        let audioLane = comp.addMutableTrack(withMediaType: .audio,
                                             preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero

        for c in clips {
            let asset = AVURLAsset(url: c.url)
            let assetSeconds = (try? await asset.load(.duration).seconds) ?? 0
            let offset = max(0, min(c.offset, max(0, assetSeconds - 0.2)))
            let dur = min(max(0.2, c.duration), max(0.2, assetSeconds - offset))
            let range = CMTimeRange(
                start: CMTime(seconds: offset, preferredTimescale: 600),
                duration: CMTime(seconds: dur, preferredTimescale: 600))

            guard let v = try await asset.loadTracks(withMediaType: .video).first else { continue }
            guard let videoLane else { continue }
            try videoLane.insertTimeRange(range, of: v, at: cursor)

            if let a = try? await asset.loadTracks(withMediaType: .audio).first,
               let audioLane {
                try? audioLane.insertTimeRange(range, of: a, at: cursor)
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }

        // 没音频就删掉空轨，避免导出器为一条空音轨报错
        if let a = audioLane, a.segments.isEmpty {
            comp.removeTrack(a)
        }
        return comp
    }

    /// stallLimit > 0 时，进度 stallLimit 秒不动就取消（远端取不动了就走兜底）
    private static func run(_ session: AVAssetExportSession,
                            stallLimit: TimeInterval,
                            progress: @escaping (Double) -> Void) async -> Bool {
        var lastValue = -1.0
        var lastChange = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            let p = Double(session.progress)
            progress(p)
            if p > lastValue + 0.001 {
                lastValue = p
                lastChange = Date()
            } else if stallLimit > 0, Date().timeIntervalSince(lastChange) > stallLimit {
                session.cancelExport()
                lastChange = Date()
            }
        }
        let ok: Bool = await withCheckedContinuation { cont in
            session.exportAsynchronously {
                cont.resume(returning: session.status == .completed)
            }
        }
        timer.invalidate()
        if ok { progress(1) }
        return ok
    }
}

// MARK: - 滚轮选时（像调闹钟）

struct TimeWheelSheet: View {
    let title: String
    @Binding var seconds: Double
    @Environment(\.dismiss) private var dismiss

    @State private var h: Int
    @State private var m: Int
    @State private var s: Int

    init(title: String, seconds: Binding<Double>) {
        self.title = title
        self._seconds = seconds
        let total = max(0, min(86399, Int(seconds.wrappedValue.rounded())))
        _h = State(initialValue: (total / 3600) % 24)
        _m = State(initialValue: (total % 3600) / 60)
        _s = State(initialValue: total % 60)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 2) {
                HStack(spacing: 0) {
                    wheel($h, 0..<24).frame(width: 76)
                    unit("时")
                    wheel($m, 0..<60).frame(width: 76)
                    unit("分")
                    wheel($s, 0..<60).frame(width: 76)
                    unit("秒")
                }
                .frame(height: 186)

                Text(String(format: "%02d:%02d:%02d", h, m, s))
                    .font(.system(.headline, design: .monospaced))
                    .foregroundColor(.secondary)

                Spacer(minLength: 0)
            }
            .padding(.top, 6)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(leading: Button("取消") { dismiss() },
                                trailing: Button("确定") {
                seconds = Double(h * 3600 + m * 60 + s)
                dismiss()
            })
        }
        .presentationDetents([.height(300)])
    }

    private func unit(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundColor(.secondary)
            .frame(width: 22)
    }

    private func wheel(_ binding: Binding<Int>, _ range: Range<Int>) -> some View {
        Picker("", selection: binding) {
            ForEach(range, id: \.self) { v in
                Text(String(format: "%02d", v)).tag(v)
            }
        }
        .pickerStyle(.wheel)
        .labelsHidden()
        .clipped()
    }
}
