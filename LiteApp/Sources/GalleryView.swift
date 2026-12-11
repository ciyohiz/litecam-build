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

// MARK: - 时间轴（播放头固定居中，拖时间轴定位）

struct TimelineOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct VideoTimelineView: View {
    @EnvironmentObject var device: DeviceModel
    @ObservedObject var model: GalleryModel

    @State private var player = AVPlayer()
    @State private var currentFile: RecFile?
    @State private var playhead: Double = 0        // 当前播放位置（当天零点起的秒）
    @State private var centerTime: Double = 0      // 中线对准的时间
    @State private var dayKey: String = ""
    @State private var playing = false
    @State private var showExport = false
    @State private var observer: Any?

    @State private var pxPerSec: CGFloat = 0.35
    @State private var zoomBase: CGFloat = 0.35
    @State private var autoScrollAt = Date.distantPast
    @State private var seekTask: Task<Void, Never>?

    private let gap: CGFloat = 8
    private let minZoom: CGFloat = 0.04
    private let maxZoom: CGFloat = 12

    private struct Seg: Identifiable {
        let id: String
        let file: RecFile
        let x: CGFloat
        let w: CGFloat
    }

    private var days: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for f in model.videos where !seen.contains(f.dayKey) {
            seen.insert(f.dayKey)
            out.append(f.dayKey)
        }
        return out
    }

    private var dayFiles: [RecFile] {
        model.videos.filter { $0.dayKey == dayKey }.sorted { $0.secondsOfDay < $1.secondsOfDay }
    }

    /// 每段按时长画，段间固定 8pt：没有录像的时段被压掉
    private var segs: [Seg] {
        var out: [Seg] = []
        var x: CGFloat = 12
        for f in dayFiles {
            let w = max(3, CGFloat(f.durationSec) * pxPerSec)
            out.append(Seg(id: f.name, file: f, x: x, w: w))
            x += w + gap
        }
        return out
    }

    private var totalWidth: CGFloat {
        max(360, (segs.last.map { $0.x + $0.w } ?? 0) + 20)
    }

    private var focusSec: Double { playing ? playhead : centerTime }

    private func xFor(_ sec: Double) -> CGFloat {
        if let s = segs.first(where: { sec >= $0.file.secondsOfDay && sec < $0.file.endSecondsOfDay }) {
            return s.x + CGFloat(sec - s.file.secondsOfDay) * pxPerSec
        }
        if let s = segs.last(where: { $0.file.secondsOfDay <= sec }) {
            return s.x + s.w
        }
        return segs.first?.x ?? 12
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 8) {
                VideoPlayer(player: player)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .background(Color.black)
                    .cornerRadius(8)
                    .padding(.horizontal, 10)

                dayChips
                timeline(proxy)
                controls(proxy)

                Text("拖时间轴把想看的时刻对到中线，松手就从那里播；双指可缩放")
                    .font(.caption2)
                    .foregroundColor(.secondary.opacity(0.7))

                Spacer(minLength: 0)
            }
            .onAppear { bootstrap(proxy) }
            .onDisappear {
                player.pause()
                seekTask?.cancel()
                if let o = observer { player.removeTimeObserver(o); observer = nil }
            }
            .onChange(of: playhead) { _ in
                guard playing else { return }
                autoScrollAt = Date()
                proxy.scrollTo("cursor", anchor: .center)
            }
            .onChange(of: pxPerSec) { _ in
                autoScrollAt = Date()
                proxy.scrollTo("cursor", anchor: .center)
            }
            .sheet(isPresented: $showExport) {
                ExportSheet(files: dayFiles, host: device.host, dayKey: dayKey)
                    .environmentObject(device)
            }
        }
    }

    private var dayChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(days, id: \.self) { d in
                    Button {
                        dayKey = d
                        let t = dayFiles.first?.secondsOfDay ?? 12 * 3600
                        player.pause()
                        playing = false
                        centerTime = t
                        playhead = t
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

    private func timeline(_ proxy: ScrollViewProxy) -> some View {
        GeometryReader { geo in
            ZStack {
                ScrollView(.horizontal, showsIndicators: false) {
                    ZStack(alignment: .topLeading) {
                        ForEach(segs) { s in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.green.opacity(0.85))
                                .frame(width: s.w, height: 26)
                                .offset(x: s.x, y: 46)
                                .onTapGesture {
                                    seekAndCenter(s.file.secondsOfDay, proxy: proxy)
                                }

                            if s.w > 44 {
                                Text(clockText(s.file.secondsOfDay))
                                    .font(.system(size: 9))
                                    .foregroundColor(.secondary)
                                    .offset(x: s.x, y: 26)
                            }
                        }

                        // 中线锚点：跟着焦点时间跑，scrollTo 用它把时刻对到中间
                        Rectangle()
                            .fill(Color.clear)
                            .frame(width: 2, height: 100)
                            .offset(x: xFor(focusSec) - 1, y: 4)
                            .id("cursor")
                    }
                    .frame(width: totalWidth, height: 108, alignment: .topLeading)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: TimelineOffsetKey.self,
                                               value: g.frame(in: .named("tlSpace")).minX)
                    })
                }
                .coordinateSpace(name: "tlSpace")
                .onPreferenceChange(TimelineOffsetKey.self) { minX in
                    handleScroll(minX: minX, width: geo.size.width)
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6).onChanged { _ in
                        if playing {
                            player.pause()
                            playing = false
                            centerTime = playhead
                        }
                    }
                )

                centerLine
            }
        }
        .frame(height: 112)
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { v in pxPerSec = min(maxZoom, max(minZoom, zoomBase * v)) }
                .onEnded { _ in zoomBase = pxPerSec }
        )
    }

    private var centerLine: some View {
        VStack(spacing: 0) {
            Text(clockText(focusSec))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.12))
                .cornerRadius(4)
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 2, height: 62)
        }
        .frame(width: 70)
        .allowsHitTesting(false)
    }

    private func controls(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 14) {
            Button {
                if playing {
                    player.pause()
                    playing = false
                    centerTime = playhead
                } else {
                    play(at: centerTime)
                }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 32)
            }
            .buttonStyle(.bordered)

            Text(clockText(focusSec))
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.secondary)

            Spacer()

            Button {
                zoomBase = max(minZoom, pxPerSec / 1.6)
                pxPerSec = zoomBase
            } label: {
                Image(systemName: "minus.magnifyingglass").font(.system(size: 13))
            }
            .buttonStyle(.bordered)

            Button {
                zoomBase = min(maxZoom, pxPerSec * 1.6)
                pxPerSec = zoomBase
            } label: {
                Image(systemName: "plus.magnifyingglass").font(.system(size: 13))
            }
            .buttonStyle(.bordered)

            Button {
                showExport = true
            } label: {
                Label("下载", systemImage: "square.and.arrow.down")
                    .font(.footnote)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 14)
    }

    // MARK: - 滚动 / 时间映射

    private func handleScroll(minX: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        if Date().timeIntervalSince(autoScrollAt) < 0.6 { return }   // 自己滚出来的，不算用户拖
        let t = timeAt(x: -minX + width / 2)
        if abs(t - centerTime) > 0.1 { centerTime = t }
        schedulePlay(t)
    }

    private func timeAt(x: CGFloat) -> Double {
        for s in segs where x >= s.x && x <= s.x + s.w {
            let t = s.file.secondsOfDay + Double((x - s.x) / pxPerSec)
            return min(t, s.file.endSecondsOfDay)
        }
        if let s = segs.last(where: { $0.x + $0.w < x }) { return s.file.endSecondsOfDay }
        if let s = segs.first(where: { $0.x > x }) { return s.file.secondsOfDay }
        return centerTime
    }

    private func schedulePlay(_ t: Double) {
        seekTask?.cancel()
        guard !playing else { return }
        seekTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            if Task.isCancelled { return }
            if !self.playing { self.play(at: t) }
        }
    }

    private func seekAndCenter(_ sec: Double, proxy: ScrollViewProxy) {
        play(at: sec)
        autoScrollAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            proxy.scrollTo("cursor", anchor: .center)
        }
    }

    private func clockText(_ sec: Double) -> String {
        let s = Int(sec)
        return String(format: "%02d:%02d:%02d", (s / 3600) % 24, (s % 3600) / 60, s % 60)
    }

    private func dayLabel(_ key: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: key) else { return key }
        if Calendar.current.isDateInToday(d) { return "今天" }
        let out = DateFormatter()
        out.dateFormat = "MM-dd"
        return out.string(from: d)
    }

    // MARK: - 播放

    private func bootstrap(_ proxy: ScrollViewProxy) {
        guard observer == nil else { return }
        if dayKey.isEmpty { dayKey = days.first ?? "" }
        let t = dayFiles.first?.secondsOfDay ?? 12 * 3600
        if centerTime == 0 { centerTime = t }
        if playhead == 0 { playhead = t }
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { time in
            guard let f = currentFile else { return }
            playhead = f.secondsOfDay + time.seconds
            if f.durationSec > 0, time.seconds >= f.durationSec - 0.3 {
                advance(from: f)
            }
        }
        autoScrollAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            proxy.scrollTo("cursor", anchor: .center)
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
        centerTime = sec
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
            centerTime = playhead
            return
        }
        play(at: dayFiles[idx + 1].secondsOfDay)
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
                        .navigationBarItems(trailing: Button("关闭") { viewing = nil })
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
