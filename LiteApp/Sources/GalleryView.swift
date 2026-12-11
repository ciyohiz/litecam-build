import SwiftUI
import AVKit
import UIKit

struct GalleryView: View {
    @EnvironmentObject var device: DeviceModel
    @StateObject private var model = GalleryModel()
    @State private var kind = 0          // 0 视频，1 照片

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Picker("", selection: $kind) {
                    Text("视频").tag(0)
                    Text("照片").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 6)

                if kind == 0 {
                    VideoArea(model: model)
                } else {
                    PhotoArea(model: model)
                }
            }
            .navigationTitle(kind == 0 ? "录像 \(model.videos.count)" : "照片 \(model.photos.count)")
            .navigationBarTitleDisplayMode(.inline)
            .task { await model.load(kind: kind, host: device.host) }
            .onChange(of: kind) { newValue in
                Task { await model.load(kind: newValue, host: device.host) }
            }
        }
    }
}

// MARK: - 视频区（时间轴 / 列表）

struct VideoArea: View {
    @EnvironmentObject var device: DeviceModel
    @ObservedObject var model: GalleryModel
    @State private var showList = false
    @State private var selectionMode = false
    @State private var selected = Set<String>()
    @State private var confirmDelete = false
    @StateObject private var thumbs = ThumbStore()

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Picker("", selection: $showList) {
                    Text("时间轴").tag(false)
                    Text("列表").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                Spacer()
                if showList {
                    Button(selectionMode ? "完成" : "选择") {
                        selectionMode.toggle()
                        if !selectionMode { selected.removeAll() }
                    }
                    .font(.footnote)
                    if selectionMode {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Text(selected.isEmpty ? "删除" : "删除 \(selected.count)")
                                .font(.footnote)
                        }
                        .disabled(selected.isEmpty)
                    }
                } else {
                    Button {
                        Task { await model.load(kind: 0, host: device.host) }
                    } label: {
                        Image(systemName: "arrow.clockwise").font(.footnote)
                    }
                }
            }
            .padding(.horizontal)

            if model.loading && model.videos.isEmpty {
                ProgressView("读取列表…").frame(maxHeight: .infinity)
            } else if model.videos.isEmpty {
                ContentUnavailableViewCompat(text: model.errorText ?? "没有录像")
            } else if showList {
                listBody
            } else {
                VideoTimelineView(model: model)
            }
        }
        .confirmationDialog("删除选中的 \(selected.count) 个录像？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                let files = model.videos.filter { selected.contains($0.name) }
                Task {
                    let n = await model.delete(files, host: device.host)
                    device.append("删除录像 \(n)/\(files.count)")
                    selected.removeAll()
                    selectionMode = false
                    await model.load(kind: 0, host: device.host)
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var listBody: some View {
        List(model.videos) { f in
            Button {
                if selectionMode {
                    if selected.contains(f.name) { selected.remove(f.name) }
                    else { selected.insert(f.name) }
                }
            } label: {
                HStack(spacing: 10) {
                    if selectionMode {
                        Image(systemName: selected.contains(f.name) ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(selected.contains(f.name) ? .accentColor : .secondary)
                    }
                    ThumbBox(file: f, host: device.host, store: thumbs, width: 96, height: 54)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(f.timeText).font(.body)
                        HStack(spacing: 8) {
                            Text(f.durationText)
                            Text(f.sizeText)
                            Text(f.detail)
                        }
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    }
                    Spacer()
                }
            }
        }
        .listStyle(.plain)
    }
}

// MARK: - 时间轴

struct VideoTimelineView: View {
    @EnvironmentObject var device: DeviceModel
    @ObservedObject var model: GalleryModel

    @State private var player = AVPlayer()
    @State private var currentFile: RecFile?
    @State private var playhead: Double = 0        // 当天零点起的秒
    @State private var dayKey: String = ""
    @State private var playing = false
    @State private var showExport = false
    @State private var observer: Any?

    private let hourWidth: CGFloat = 300

    private var days: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for f in model.videos {
            if !seen.contains(f.dayKey) {
                seen.insert(f.dayKey)
                out.append(f.dayKey)
            }
        }
        return out
    }

    private var dayFiles: [RecFile] {
        model.videos.filter { $0.dayKey == dayKey }.sorted { $0.secondsOfDay < $1.secondsOfDay }
    }

    var body: some View {
        VStack(spacing: 8) {
            VideoPlayer(player: player)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(Color.black)
                .cornerRadius(8)
                .padding(.horizontal, 10)

            dayChips

            timeline
                .frame(height: 118)

            HStack(spacing: 14) {
                Button {
                    if playing { player.pause() } else { play(at: playhead) }
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 36, height: 32)
                }
                .buttonStyle(.bordered)

                Text(clockText(playhead))
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(.secondary)

                Spacer()

                Button {
                    showExport = true
                } label: {
                    Label("下载视频", systemImage: "square.and.arrow.down")
                        .font(.footnote)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14)

            Spacer(minLength: 0)
        }
        .onAppear { bootstrap() }
        .onDisappear {
            player.pause()
            if let o = observer { player.removeTimeObserver(o); observer = nil }
        }
        .sheet(isPresented: $showExport) {
            ExportSheet(files: dayFiles, host: device.host, dayKey: dayKey)
                .environmentObject(device)
        }
    }

    private var dayChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(days, id: \.self) { d in
                    Button {
                        dayKey = d
                        playhead = dayFiles.first?.secondsOfDay ?? 12 * 3600
                        playing = false
                        player.pause()
                    } label: {
                        Text(dayLabel(d))
                            .font(.footnote)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(dayKey == d ? Color.accentColor : Color.secondary.opacity(0.15))
                            .foregroundColor(dayKey == d ? .white : .primary)
                            .clipShape(Capsule())
                    }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                ZStack(alignment: .topLeading) {
                    // 刻度
                    ForEach(0..<144, id: \.self) { i in   // 每 10 分钟
                        let x = CGFloat(i) * hourWidth / 6
                        Rectangle()
                            .fill(Color.secondary.opacity(i % 6 == 0 ? 0.45 : 0.18))
                            .frame(width: 1, height: i % 6 == 0 ? 12 : 6)
                            .offset(x: x, y: 74)
                        if i % 6 == 0 {
                            Text(clockText(Double(i) * 600))
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                                .offset(x: x + 2, y: 90)
                        }
                    }

                    // 绿条
                    ForEach(dayFiles) { f in
                        let x = CGFloat(f.secondsOfDay) * hourWidth / 3600
                        let w = max(2, CGFloat(f.durationSec) * hourWidth / 3600)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.green.opacity(0.85))
                            .frame(width: w, height: 26)
                            .offset(x: x, y: 44)
                            .onTapGesture {
                                play(at: f.secondsOfDay)
                            }
                    }

                    // 播放头
                    let px = CGFloat(playhead) * hourWidth / 3600
                    VStack(spacing: 0) {
                        Text(clockText(playhead))
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.12))
                            .cornerRadius(4)
                        Rectangle()
                            .fill(Color.primary)
                            .frame(width: 2, height: 48)
                    }
                    .offset(x: px - 16, y: 0)
                    .frame(width: 32, alignment: .center)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                let t = Double((px + v.translation.width) / hourWidth * 3600)
                                playhead = min(max(t, 0), 86399)
                            }
                            .onEnded { _ in
                                play(at: playhead)
                            }
                    )
                    .id("playhead")
                }
                .frame(width: 24 * hourWidth, height: 110, alignment: .topLeading)
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    proxy.scrollTo("playhead", anchor: .center)
                }
            }
        }
    }

    // MARK: - 播放

    private func bootstrap() {
        guard observer == nil else { return }
        if dayKey.isEmpty { dayKey = days.first ?? "" }
        if playhead == 0 { playhead = dayFiles.first?.secondsOfDay ?? 12 * 3600 }
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { t in
            guard let f = currentFile else { return }
            playhead = f.secondsOfDay + t.seconds
            if f.durationSec > 0, t.seconds >= f.durationSec - 0.3 {
                advance(from: f)
            }
        }
    }

    private func fileContaining(_ sec: Double) -> RecFile? {
        dayFiles.first { sec >= $0.secondsOfDay && sec < $0.endSecondsOfDay }
            ?? dayFiles.last { $0.secondsOfDay <= sec }
    }

    private func play(at sec: Double) {
        guard let f = fileContaining(sec), let url = f.url(host: device.host) else { return }
        let offset = max(0, sec - f.secondsOfDay)
        if currentFile?.name != f.name {
            currentFile = f
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
        }
        playhead = sec
        player.seek(to: CMTime(seconds: offset, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            self.player.play()
            self.playing = true
        }
    }

    private func advance(from f: RecFile) {
        guard let idx = dayFiles.firstIndex(where: { $0.name == f.name }),
              idx + 1 < dayFiles.count else {
            player.pause()
            playing = false
            return
        }
        let next = dayFiles[idx + 1]
        play(at: next.secondsOfDay)
    }

    private func clockText(_ sec: Double) -> String {
        let s = Int(sec)
        return String(format: "%02d:%02d", (s / 3600) % 24, (s % 3600) / 60)
    }

    private func dayLabel(_ key: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: key) else { return key }
        let today = Calendar.current.startOfDay(for: Date())
        if Calendar.current.isDate(d, inSameDayAs: today) { return "今天" }
        let out = DateFormatter()
        out.dateFormat = "MM-dd"
        return out.string(from: d)
    }
}

// MARK: - 照片区

struct PhotoArea: View {
    @EnvironmentObject var device: DeviceModel
    @ObservedObject var model: GalleryModel
    @StateObject private var thumbs = ThumbStore()
    @State private var selectionMode = false
    @State private var selected = Set<String>()
    @State private var confirmDelete = false
    @State private var viewing: RecFile?

    private let cols = [GridItem(.adaptive(minimum: 108), spacing: 4)]

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("\(model.photos.count) 张").font(.footnote).foregroundColor(.secondary)
                Spacer()
                Button(selectionMode ? "完成" : "选择") {
                    selectionMode.toggle()
                    if !selectionMode { selected.removeAll() }
                }
                .font(.footnote)
                if selectionMode {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Text(selected.isEmpty ? "删除" : "删除 \(selected.count)").font(.footnote)
                    }
                    .disabled(selected.isEmpty)
                }
            }
            .padding(.horizontal)

            if model.loading && model.photos.isEmpty {
                ProgressView("读取列表…").frame(maxHeight: .infinity)
            } else if model.photos.isEmpty {
                ContentUnavailableViewCompat(text: model.errorText ?? "没有照片")
            } else {
                ScrollView {
                    LazyVGrid(columns: cols, spacing: 4) {
                        ForEach(model.photos) { f in
                            ZStack(alignment: .topTrailing) {
                                ThumbBox(file: f, host: device.host, store: thumbs, width: 108, height: 108)
                                if selectionMode {
                                    Image(systemName: selected.contains(f.name) ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 18))
                                        .foregroundColor(selected.contains(f.name) ? .accentColor : .white)
                                        .padding(4)
                                        .shadow(radius: 2)
                                }
                            }
                            .onTapGesture {
                                if selectionMode {
                                    if selected.contains(f.name) { selected.remove(f.name) }
                                    else { selected.insert(f.name) }
                                } else {
                                    viewing = f
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
        .confirmationDialog("删除选中的 \(selected.count) 张照片？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                let files = model.photos.filter { selected.contains($0.name) }
                Task {
                    let n = await model.delete(files, host: device.host)
                    device.append("删除照片 \(n)/\(files.count)")
                    selected.removeAll()
                    selectionMode = false
                    thumbs.clear()
                    await model.load(kind: 1, host: device.host)
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $viewing) { f in
            NavigationStack {
                if let u = f.url(host: device.host) {
                    RemotePhotoView(url: u)
                        .navigationTitle(f.timeText)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("关闭") { viewing = nil }
                            }
                        }
                }
            }
        }
    }
}

// MARK: - 缩略图方块

struct ThumbBox: View {
    let file: RecFile
    let host: String
    @ObservedObject var store: ThumbStore
    var width: CGFloat
    var height: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.15))
            if let img = store.images[file.name] {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: file.isPhoto ? "photo" : "film")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { store.request(file, host: host) }
    }
}

// MARK: - 远程照片查看器

struct RemotePhotoView: View {
    let url: URL
    @State private var image: UIImage?
    @State private var failed: String?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { v in scale = min(max(lastScale * v, 1), 6) }
                            .onEnded { _ in lastScale = scale }
                    )
                    .onTapGesture(count: 2) {
                        scale = 1
                        lastScale = 1
                    }
            } else if let failed {
                Text(failed)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding()
            } else {
                ProgressView().tint(.white)
            }
        }
        .task { await load() }
    }

    private func load() async {
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                failed = "图片 HTTP 错误"
                return
            }
            guard let img = UIImage(data: data) else {
                failed = "解码失败（\(data.count) 字节）"
                return
            }
            image = img
        } catch {
            failed = "下载失败：\(error.localizedDescription)"
        }
    }
}

/// iOS 16 没有 ContentUnavailableView
struct ContentUnavailableViewCompat: View {
    let text: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "film")
                .font(.system(size: 36))
                .foregroundColor(.gray)
            Text(text)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
