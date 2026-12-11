import SwiftUI
import UIKit

/// 按时间范围导出录像，支持反选（只导范围外的）
struct ExportSheet: View {
    @EnvironmentObject var device: DeviceModel
    @Environment(\.dismiss) private var dismiss

    let files: [RecFile]
    let host: String
    let dayKey: String

    @State private var fromSec: Double
    @State private var toSec: Double
    @State private var invert = false
    @State private var busy = false
    @State private var progressText = ""
    @State private var shareItems: [URL] = []
    @State private var showShare = false
    @State private var errorText: String?

    init(files: [RecFile], host: String, dayKey: String) {
        self.files = files
        self.host = host
        self.dayKey = dayKey
        let first = files.first?.secondsOfDay ?? 0
        let last = files.map { $0.endSecondsOfDay }.max() ?? 3600
        _fromSec = State(initialValue: first)
        _toSec = State(initialValue: max(last, first + 60))
    }

    private var picked: [RecFile] {
        let inRange = files.filter { $0.endSecondsOfDay > fromSec && $0.secondsOfDay < toSec }
        if !invert { return inRange }
        let names = Set(inRange.map { $0.name })
        return files.filter { !names.contains($0.name) }
    }

    private var totalBytes: Int64 {
        picked.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("日期", value: dayKey)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("起").font(.footnote)
                            Spacer()
                            Text(clock(fromSec)).font(.system(.footnote, design: .monospaced))
                        }
                        Slider(value: $fromSec, in: 0...86340, step: 60)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("止").font(.footnote)
                            Spacer()
                            Text(clock(toSec)).font(.system(.footnote, design: .monospaced))
                        }
                        Slider(value: $toSec, in: 0...86400, step: 60)
                    }
                    Toggle("反选（只导出这个范围之外的）", isOn: $invert)
                } header: {
                    Text("时间范围")
                } footer: {
                    Text("范围按文件名里的开始时间和时长判断，跨范围的录像整段导出。")
                }

                Section {
                    LabeledContent("选中", value: "\(picked.count) 个")
                    LabeledContent("合计", value: ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                    if !progressText.isEmpty {
                        Text(progressText).font(.footnote).foregroundColor(.secondary)
                    }
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundColor(.red)
                    }
                }

                Section {
                    Button {
                        Task { await runExport() }
                    } label: {
                        HStack {
                            Spacer()
                            if busy {
                                ProgressView().padding(.trailing, 6)
                            }
                            Text(busy ? "导出中…" : "导出到文件")
                            Spacer()
                        }
                    }
                    .disabled(busy || picked.isEmpty)
                }
            }
            .navigationTitle("下载视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(items: shareItems)
            }
        }
    }

    private func clock(_ sec: Double) -> String {
        let s = Int(sec)
        return String(format: "%02d:%02d", (s / 3600) % 24, (s % 3600) / 60)
    }

    private func runExport() async {
        busy = true
        errorText = nil
        shareItems = []
        let list = picked
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteCam-\(dayKey)-\(Int(Date().timeIntervalSince1970))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var urls: [URL] = []
        for (i, f) in list.enumerated() {
            progressText = "下载 \(i + 1)/\(list.count) · \(f.timeText) · \(f.sizeText)"
            guard let u = f.url(host: host) else { continue }
            do {
                let (tmp, _) = try await URLSession.shared.download(from: u)
                let dest = dir.appendingPathComponent(f.name)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                urls.append(dest)
            } catch {
                errorText = "\(f.name) 下载失败：\(error.localizedDescription)"
            }
        }
        progressText = "完成 \(urls.count)/\(list.count)"
        device.append("导出 \(urls.count)/\(list.count) 段到 \(dir.lastPathComponent)")
        shareItems = urls
        busy = false
        if !urls.isEmpty { showShare = true }
    }
}
