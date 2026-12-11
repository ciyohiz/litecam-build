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
    @State private var fromText: String = ""
    @State private var toText: String = ""
    @State private var editError: String?
    @State private var busy = false
    @State private var progress: Double = 0
    @State private var stage = ""
    @State private var shareItems: [URL] = []
    @State private var showShare = false
    @State private var errorText: String?

    init(files: [RecFile], host: String, dayKey: String) {
        self.files = files
        self.host = host
        self.dayKey = dayKey
        let first = files.first?.secondsOfDay ?? 0
        let last = files.map { $0.endSecondsOfDay }.max() ?? 3600
        let a = first
        let b = max(last, first + 10)
        _fromSec = State(initialValue: a)
        _toSec = State(initialValue: b)
        _fromText = State(initialValue: ExportSheet.clockText(a))
        _toText = State(initialValue: ExportSheet.clockText(b))
    }

    /// 需要下载的文件与在文件内的裁剪区间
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

    private var needBytes: Int64 {
        clips.reduce(0) { $0 + $1.file.size }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("日期", value: dayKey)
                    HStack {
                        Text("起始")
                        Spacer()
                        TextField("HH:mm:ss", text: $fromText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 130)
                            .onChange(of: fromText) { t in applyFrom(t) }
                            .onSubmit { fromText = ExportSheet.clockText(fromSec) }
                    }
                    HStack {
                        Text("截止")
                        Spacer()
                        TextField("HH:mm:ss", text: $toText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 130)
                            .onChange(of: toText) { t in applyTo(t) }
                            .onSubmit { toText = ExportSheet.clockText(toSec) }
                    }
                    if let editError {
                        Text(editError).font(.footnote).foregroundColor(.red)
                    }
                } header: {
                    Text("时间范围（精确到秒）")
                } footer: {
                    Text("直接输入时间，如 12:05:30，也可只写 120530 或 12:05；只导出这段时间，跨多个录像文件时自动拼接成一段。")
                }

                Section {
                    LabeledContent("成片时长", value: durationText(outDuration))
                    LabeledContent("涉及文件", value: "\(clips.count) 个")
                    LabeledContent("需下载", value: ByteCountFormatter.string(fromByteCount: needBytes, countStyle: .file))
                }

                Section {
                    if busy {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: progress)
                            HStack {
                                Text(stage).font(.footnote).foregroundColor(.secondary)
                                Spacer()
                                Text("\(Int(progress * 100))%")
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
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
                            Text(busy ? "导出中…" : "导出所选时间段")
                            Spacer()
                        }
                    }
                    .disabled(busy || clips.isEmpty || editError != nil)
                }
            }
            .navigationTitle("导出视频")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarItems(trailing: Button("关闭") { dismiss() })
            .sheet(isPresented: $showShare) {
                ShareSheet(items: shareItems)
            }
        }
    }

    private func clock(_ sec: Double) -> String {
        let s = Int(sec)
        return String(format: "%02d:%02d:%02d", (s / 3600) % 24, (s % 3600) / 60, s % 60)
    }

    // MARK: - 时间输入

    static func clockText(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded()))
        return String(format: "%02d:%02d:%02d", (s / 3600) % 24, (s % 3600) / 60, s % 60)
    }

    /// 支持 12:05:30 / 12:05 / 120530 / 1205 / 12
    private func parseTime(_ raw: String) -> Double? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        let parts = t.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        var total: Int?

        if parts.count >= 2 {
            guard let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
            let sec = parts.count >= 3 ? Int(parts[2]) : 0
            guard let s = sec else { return nil }
            total = h * 3600 + m * 60 + s
        } else {
            let d = t.filter { $0.isNumber }
            switch d.count {
            case 6:
                total = Int(d.prefix(2))! * 3600 + Int(d.dropFirst(2).prefix(2))! * 60 + Int(d.suffix(2))!
            case 4:
                total = Int(d.prefix(2))! * 3600 + Int(d.suffix(2))! * 60
            case 3:
                total = Int(d.prefix(1))! * 3600 + Int(d.dropFirst(1).prefix(1))! * 60 + Int(d.suffix(1))!
            case 1, 2:
                total = Int(d)! * 3600
            default:
                total = nil
            }
        }

        guard let v = total, v >= 0, v <= 86399 else { return nil }
        return Double(v)
    }

    private func applyFrom(_ t: String) {
        guard let v = parseTime(t) else {
            editError = "起始时间格式不对，用 HH:mm:ss（如 12:05:30）"
            return
        }
        fromSec = v
        editError = v >= toSec ? "起始时间必须早于截止时间" : nil
    }

    private func applyTo(_ t: String) {
        guard let v = parseTime(t) else {
            editError = "截止时间格式不对，用 HH:mm:ss（如 12:05:40）"
            return
        }
        toSec = v
        editError = fromSec >= v ? "截止时间必须晚于起始时间" : nil
    }

    private func durationText(_ sec: Double) -> String {
        let s = Int(sec.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - 导出流程

    private func runExport() async {
        busy = true
        errorText = nil
        shareItems = []
        progress = 0
        let list = clips
        guard !list.isEmpty else { busy = false; return }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteCam-\(dayKey)-\(Int(Date().timeIntervalSince1970))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1) 下载（0-60%），按文件字节数加权
        let totalBytes = max(1, needBytes)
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

        // 2) 拼接 + 裁剪（60-100%）
        stage = "合成 \(durationText(outDuration)) 片段"
        let out = dir.appendingPathComponent("clip-\(dayKey)-\(Int(fromSec))-\(Int(toSec)).mp4")
        let inputs = list.compactMap { c -> (url: URL, offset: Double, duration: Double)? in
            guard let u = localURLs[c.file.name] else { return nil }
            return (url: u, offset: c.offset, duration: c.duration)
        }
        do {
            try await ClipExporter.export(clips: inputs, to: out) { p in
                self.progress = 0.6 + 0.4 * p
            }
            progress = 1
            let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int64) ?? nil
            stage = "完成 · " + ByteCountFormatter.string(fromByteCount: size ?? 0, countStyle: .file)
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

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        Task { @MainActor in
            guard let dest = self.destination else { return }
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: location, to: dest)
                self.finish(.success(dest))
            } catch {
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
    static func export(clips: [(url: URL, offset: Double, duration: Double)],
                       to output: URL,
                       progress: @escaping (Double) -> Void) async throws {
        let comp = AVMutableComposition()
        var cursor = CMTime.zero

        for c in clips {
            let asset = AVURLAsset(url: c.url)
            let range = CMTimeRange(
                start: CMTime(seconds: max(0, c.offset), preferredTimescale: 600),
                duration: CMTime(seconds: max(0.2, c.duration), preferredTimescale: 600))

            if let v = try await asset.loadTracks(withMediaType: .video).first,
               let track = comp.addMutableTrack(withMediaType: .video,
                                                preferredTrackID: kCMPersistentTrackID_Invalid) {
                try track.insertTimeRange(range, of: v, at: cursor)
            }
            if let a = try? await asset.loadTracks(withMediaType: .audio).first,
               let atrack = comp.addMutableTrack(withMediaType: .audio,
                                                 preferredTrackID: kCMPersistentTrackID_Invalid) {
                try? atrack.insertTimeRange(range, of: a, at: cursor)
            }
            cursor = CMTimeAdd(cursor, range.duration)
        }

        try? FileManager.default.removeItem(at: output)

        // 优先直通（不重编码，快）；失败再重编码
        if let s = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) {
            s.outputURL = output
            s.outputFileType = .mp4
            s.shouldOptimizeForNetworkUse = false
            let ok = await run(s, progress: progress)
            if ok, FileManager.default.fileExists(atPath: output.path) { return }
        }

        guard let re = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "LiteCam", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建导出会话"])
        }
        re.outputURL = output
        re.outputFileType = .mp4
        let ok = await run(re, progress: progress)
        if !ok {
            throw re.error ?? NSError(domain: "LiteCam", code: -2,
                                      userInfo: [NSLocalizedDescriptionKey: "导出失败"])
        }
    }

    private static func run(_ session: AVAssetExportSession,
                            progress: @escaping (Double) -> Void) async -> Bool {
        let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            progress(Double(session.progress))
        }
        let ok: Bool = await withCheckedContinuation { cont in
            session.exportAsynchronously {
                cont.resume(returning: session.status == .completed)
            }
        }
        timer.invalidate()
        progress(1)
        return ok
    }
}
