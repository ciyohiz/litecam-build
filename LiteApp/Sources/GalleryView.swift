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

// MARK: - 时间轴数据

struct TimelineSeg {
    let x: CGFloat
    let w: CGFloat
    let start: Double
    let dur: Double
    let label: String
    var end: Double { start + dur }
}

// MARK: - UIKit 时间轴（UIScrollView 承载，播放头固定居中）

final class TimelineCoordinator: NSObject, UIScrollViewDelegate {
    var segs: [TimelineSeg] = []
    var pxPerSec: CGFloat = 0.35
    var padX: CGFloat = 0
    var revision = ""
    var lastWidth: CGFloat = 0
    var lastLen: CGFloat = 0
    var centerTick = -1
    var isScrubbing = false
    var suppressUntil = Date.distantPast
    var lastReported: Double = -1
    var lastReportAt = Date.distantPast
    /// true = 竖向标尺（横屏右侧），滚动轴是 y
    var vertical = false

    var onScrub: ((Double) -> Void)?
    var onSettle: ((Double) -> Void)?
    var onTap: ((Double) -> Void)?
    var onBeginDrag: (() -> Void)?

    weak var scroll: UIScrollView?

    func time(atContentX cx: CGFloat) -> Double {
        let x = cx - padX
        for s in segs where x >= s.x && x <= s.x + s.w {
            return min(s.start + Double((x - s.x) / pxPerSec), s.end)
        }
        if let s = segs.last(where: { $0.x + $0.w < x }) { return s.end }
        if let s = segs.first(where: { $0.x > x }) { return s.start }
        return 0
    }

    func contentX(for t: Double) -> CGFloat {
        if let s = segs.first(where: { t >= $0.start && t < $0.end }) {
            return s.x + CGFloat(t - s.start) * pxPerSec
        }
        if let s = segs.last(where: { $0.start <= t }) { return s.x + s.w }
        return segs.first?.x ?? 0
    }

    /// 视口里中线的位置（沿滚动轴）
    private func axisCenter(_ sv: UIScrollView) -> CGFloat {
        vertical ? sv.contentOffset.y + sv.bounds.height / 2
                 : sv.contentOffset.x + sv.bounds.width / 2
    }

    private func axisLength(_ sv: UIScrollView) -> CGFloat {
        vertical ? sv.bounds.height : sv.bounds.width
    }

    private func contentLength(_ sv: UIScrollView) -> CGFloat {
        vertical ? sv.contentSize.height : sv.contentSize.width
    }

    var centerTime: Double {
        guard let sv = scroll else { return 0 }
        return time(atContentX: axisCenter(sv))
    }

    func center(on t: Double, animated: Bool) {
        guard let sv = scroll else { return }
        let len = axisLength(sv)
        guard len > 0 else { return }
        let c = padX + contentX(for: t) - len / 2
        let maxC = max(0, contentLength(sv) - len)
        let v = min(max(0, c), maxC)
        sv.setContentOffset(vertical ? CGPoint(x: 0, y: v) : CGPoint(x: v, y: 0),
                            animated: animated)
    }

    func scrollViewWillBeginDragging(_ sv: UIScrollView) {
        isScrubbing = true
        onBeginDrag?()
    }

    func scrollViewDidScroll(_ sv: UIScrollView) {
        // 用户手指在拖 / 惯性中，永远要上报；只有纯程序滚动才按时间戳屏蔽
        if !isScrubbing, Date() < suppressUntil { return }
        let t = time(atContentX: axisCenter(sv))
        let now = Date()
        if abs(t - lastReported) > 0.2, now.timeIntervalSince(lastReportAt) > 0.04 {
            lastReported = t
            lastReportAt = now
            onScrub?(t)
        }
    }

    func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            isScrubbing = false
            settle()
        }
    }

    func scrollViewDidEndDecelerating(_ sv: UIScrollView) {
        isScrubbing = false
        if Date() >= suppressUntil { settle() }
    }

    private func settle() {
        guard let sv = scroll else { return }
        onSettle?(time(atContentX: axisCenter(sv)))
    }

    @objc func handleTap(_ g: UITapGestureRecognizer) {
        guard let sv = scroll else { return }
        let p = g.location(in: sv)
        let t = vertical ? time(atContentX: p.y + sv.contentOffset.y)
                         : time(atContentX: p.x + sv.contentOffset.x)
        onTap?(t)
    }
}

struct TimelineRuler: UIViewRepresentable {
    let segments: [TimelineSeg]
    let contentWidth: CGFloat
    let pxPerSec: CGFloat
    let padX: CGFloat
    let revision: String
    let focus: Double
    let follow: Bool
    let centerTick: Int
    var vertical: Bool = false

    var onScrub: (Double) -> Void
    var onSettle: (Double) -> Void
    var onTap: (Double) -> Void
    var onBeginDrag: () -> Void

    func makeCoordinator() -> TimelineCoordinator { TimelineCoordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let sv = UIScrollView()
        sv.showsHorizontalScrollIndicator = false
        sv.showsVerticalScrollIndicator = false
        sv.alwaysBounceHorizontal = !vertical
        sv.alwaysBounceVertical = vertical
        sv.contentInsetAdjustmentBehavior = .never
        sv.decelerationRate = .normal
        sv.backgroundColor = .clear
        context.coordinator.scroll = sv
        context.coordinator.vertical = vertical
        sv.delegate = context.coordinator          // 关键：不设 delegate 就收不到滚动/起拖回调
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(TimelineCoordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        sv.addGestureRecognizer(tap)
        return sv
    }

    func updateUIView(_ sv: UIScrollView, context: Context) {
        let c = context.coordinator
        c.onScrub = onScrub
        c.onSettle = onSettle
        c.onTap = onTap
        c.onBeginDrag = onBeginDrag
        c.pxPerSec = pxPerSec
        c.padX = padX
        c.segs = segments
        c.vertical = vertical

        let len = vertical ? sv.bounds.height : sv.bounds.width
        let cross = vertical ? sv.bounds.width : sv.bounds.height
        let sizeChanged = abs(c.lastWidth - cross) > 0.5 || abs(c.lastLen - len) > 0.5
        if c.revision != revision || sizeChanged {
            c.revision = revision
            c.lastWidth = cross
            c.lastLen = len
            rebuild(sv)
            c.suppressUntil = Date().addingTimeInterval(0.35)
            c.center(on: focus, animated: false)
            c.centerTick = centerTick
            return
        }

        if c.centerTick != centerTick {
            c.centerTick = centerTick
            c.suppressUntil = Date().addingTimeInterval(0.35)
            c.center(on: focus, animated: false)
            return
        }

        if follow, !c.isScrubbing, abs(c.centerTime - focus) > 0.3 {
            c.suppressUntil = Date().addingTimeInterval(0.3)
            c.center(on: focus, animated: false)
        }
    }

    private func rebuild(_ sv: UIScrollView) {
        sv.subviews.forEach { if !($0 is UIImageView) { $0.removeFromSuperview() } }
        if vertical {
            let thick = sv.bounds.width
            let barW = max(24, thick - 44)
            for s in segments {
                let bar = UIView(frame: CGRect(x: (thick - barW) / 2, y: padX + s.x,
                                               width: barW, height: max(2, s.w)))
                bar.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.85)
                bar.layer.cornerRadius = 3
                sv.addSubview(bar)

                if s.w > 26 {
                    let label = UILabel(frame: CGRect(x: 8, y: padX + s.x + 2, width: thick - 12, height: 12))
                    label.text = s.label
                    label.font = UIFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
                    label.textColor = .secondaryLabel
                    label.numberOfLines = 1
                    sv.addSubview(label)
                }
            }
            sv.contentSize = CGSize(width: max(1, sv.bounds.width), height: padX * 2 + contentWidth)
            return
        }
        for s in segments {
            let bar = UIView(frame: CGRect(x: padX + s.x, y: 46,
                                           width: max(2, s.w), height: 26))
            bar.backgroundColor = UIColor.systemGreen.withAlphaComponent(0.85)
            bar.layer.cornerRadius = 3
            sv.addSubview(bar)

            if s.w > 44 {
                let label = UILabel(frame: CGRect(x: padX + s.x, y: 24, width: s.w, height: 14))
                label.text = s.label
                label.font = UIFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
                label.textColor = .secondaryLabel
                label.numberOfLines = 1
                sv.addSubview(label)
            }
        }
        sv.contentSize = CGSize(width: padX * 2 + contentWidth, height: max(112, sv.bounds.height))
    }
}

// MARK: - 时间轴视图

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
    @State private var centerTick = 0
    @State private var dayGen = 0
    @State private var showBig = false
    /// 切日期后短暂忽略时间轴回报，避免上一段（旧日期）的惯性/松手回调把中线拉回去
    @State private var reportLockUntil = Date.distantPast

    private let gap: CGFloat = 8
    private let minZoom: CGFloat = 0.04
    private let maxZoom: CGFloat = 12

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

    /// 连续录像（前后两段间隔 ≤ 5 秒）合并成一条，只有真正的时间空档才断开
    private var segments: [TimelineSeg] {
        var out: [TimelineSeg] = []
        var x: CGFloat = 12
        var curStart: Double = 0
        var curEnd: Double = 0
        var has = false

        func flush() {
            guard has else { return }
            let dur = max(0.5, curEnd - curStart)
            let w = max(3, CGFloat(dur) * pxPerSec)
            out.append(TimelineSeg(x: x, w: w, start: curStart, dur: dur,
                                   label: clockText(curStart)))
            x += w + gap
        }

        for f in dayFiles {
            if has, f.secondsOfDay - curEnd <= 5 {
                curEnd = max(curEnd, f.endSecondsOfDay)
            } else {
                flush()
                curStart = f.secondsOfDay
                curEnd = f.endSecondsOfDay
                has = true
            }
        }
        flush()
        return out
    }

    private var contentWidth: CGFloat {
        max(120, (segments.last.map { $0.x + $0.w } ?? 0) + 20)
    }

    private var focusSec: Double { playing ? playhead : centerTime }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Color.black
                if !showBig { VideoPlayer(player: player) }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .cornerRadius(8)
            .clipped()
            .padding(.horizontal, 10)

            dayChips
            timeline
            controls

            Text("拖时间轴把想看的时刻对到中线，松手就从那里播；双指可缩放")
                .font(.caption2)
                .foregroundColor(.secondary.opacity(0.7))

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
        .fullScreenCover(isPresented: $showBig) {
            bigPlayer
        }
    }

    // MARK: - 放大画面（横屏：画面 3/5，时间轴 2/5）

    private var bigPlayer: some View {
        GeometryReader { geo in
            // 系统转向成功时 geo 是横的；方向锁打开时系统不给转，就把内容自己转 90°
            let land = geo.size.width > geo.size.height
            let size = land ? geo.size : CGSize(width: geo.size.height, height: geo.size.width)
            landscapeBody(size: size)
                .frame(width: size.width, height: size.height)
                .rotationEffect(.degrees(land ? 0 : 90))
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black)
        .ignoresSafeArea()
        .statusBarHidden(true)
        .onAppear {
            Orientation.request(.landscapeRight)
        }
        .onDisappear {
            player.pause()
            playing = false
            centerTime = playhead
            centerTick += 1
            Orientation.request(.portrait)
        }
    }

    /// 横屏版式：左边画面 4/5，右边竖向时间轴 1/5
    private func landscapeBody(size: CGSize) -> some View {
        let panelW = max(132, size.width * 0.2)
        return HStack(spacing: 0) {
            ZStack {
                Color.black
                VideoPlayer(player: player)
            }
            .frame(width: size.width - panelW, height: size.height)
            .clipped()
            .overlay(alignment: .topLeading) {
                Text(clockText(focusSec))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.45))
                    .cornerRadius(6)
                    .padding(.leading, 14)
                    .padding(.top, 10)
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    showBig = false
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(8)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Circle())
                }
                .padding(.trailing, 14)
                .padding(.top, 10)
            }

            VStack(spacing: 4) {
                Text(dayLabel(dayKey))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.top, 6)

                bigTimelineV(width: panelW, height: max(120, size.height - 76))

                bigControls
                    .padding(.bottom, 6)
            }
            .frame(width: panelW, height: size.height)
            .background(Color(uiColor: .secondarySystemBackground))
        }
    }

    /// 竖向标尺：上下滑动定位，中线固定在时间轴高度的正中
    private func bigTimelineV(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            TimelineRuler(segments: segments,
                          contentWidth: contentWidth,
                          pxPerSec: pxPerSec,
                          padX: height / 2,
                          revision: "v|\(dayKey)|\(dayGen)|\(Int(pxPerSec * 1000))|\(dayFiles.count)",
                          focus: focusSec,
                          follow: playing,
                          centerTick: centerTick,
                          vertical: true,
                          onScrub: { t in
                              guard Date() >= reportLockUntil else { return }
                              centerTime = t
                          },
                          onSettle: { t in
                              guard Date() >= reportLockUntil else { return }
                              centerTime = t
                              play(at: t)
                          },
                          onTap: { t in
                              guard Date() >= reportLockUntil else { return }
                              centerTime = t
                              play(at: t)
                              centerTick += 1
                          },
                          onBeginDrag: {
                              if playing {
                                  player.pause()
                                  playing = false
                                  centerTime = playhead
                              }
                          })
            .frame(width: width, height: height)

            centerLineH(width: width)
        }
        .frame(width: width, height: height)
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { v in pxPerSec = min(maxZoom, max(minZoom, zoomBase * v)) }
                .onEnded { _ in zoomBase = pxPerSec }
        )
    }

    /// 竖向标尺的中线（横线 + 时间气泡）
    private func centerLineH(width: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
            Text(clockText(focusSec))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.accentColor)
                .cornerRadius(3)
        }
        .frame(width: width - 8, height: 18)
        .allowsHitTesting(false)
    }

    private var bigControls: some View {
        HStack(spacing: 10) {
            Button {
                togglePlay()
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 26)
            }
            .buttonStyle(.bordered)

            Button {
                showBig = false
            } label: {
                Text("退出").font(.caption)
            }
            .buttonStyle(.bordered)
        }
    }

    private var dayChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(days, id: \.self) { d in
                    Button {
                        guard d != dayKey else { return }
                        // 直接用目标日期算，别读还没刷新的 dayFiles
                        let list = model.videos.filter { $0.dayKey == d }
                            .sorted { $0.secondsOfDay < $1.secondsOfDay }
                        let t = list.first?.secondsOfDay ?? 12 * 3600
                        reportLockUntil = Date().addingTimeInterval(0.8)
                        player.pause()
                        playing = false
                        dayKey = d
                        centerTime = t
                        playhead = t
                        dayGen += 1
                        centerTick += 1
                    } label: {
                        Text(dayLabel(d))
                            .font(.footnote)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(dayKey == d ? Color.accentColor : Color.secondary.opacity(0.15))
                            .foregroundColor(dayKey == d ? .white : .primary)
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var timeline: some View {
        GeometryReader { geo in
            ZStack {
                TimelineRuler(segments: segments,
                              contentWidth: contentWidth,
                              pxPerSec: pxPerSec,
                              padX: geo.size.width / 2,
                              revision: "\(dayKey)|\(dayGen)|\(Int(pxPerSec * 1000))|\(dayFiles.count)",
                              focus: focusSec,
                              follow: playing,
                              centerTick: centerTick,
                              onScrub: { t in
                                  guard Date() >= reportLockUntil else { return }
                                  centerTime = t
                              },
                              onSettle: { t in
                                  guard Date() >= reportLockUntil else { return }
                                  centerTime = t
                                  play(at: t)
                              },
                              onTap: { t in
                                  guard Date() >= reportLockUntil else { return }
                                  centerTime = t
                                  play(at: t)
                                  centerTick += 1
                              },
                              onBeginDrag: {
                                  if playing {
                                      player.pause()
                                      playing = false
                                      centerTime = playhead
                                  }
                              })
                .frame(height: 112)

                centerLine(line: 62)
            }
        }
        .frame(height: 112)
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { v in pxPerSec = min(maxZoom, max(minZoom, zoomBase * v)) }
                .onEnded { _ in zoomBase = pxPerSec }
        )
    }

    private func centerLine(line: CGFloat) -> some View {
        VStack(spacing: 0) {
            Text(clockText(focusSec))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.12))
                .cornerRadius(4)
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 2, height: line)
        }
        .frame(width: 70)
        .allowsHitTesting(false)
    }

    private var controls: some View {
        HStack(spacing: 14) {
            Button {
                togglePlay()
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
                showBig = true
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13))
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

    private func bootstrap() {
        guard observer == nil else { return }
        if dayKey.isEmpty { dayKey = days.first ?? "" }
        let t = dayFiles.first?.secondsOfDay ?? 12 * 3600
        if centerTime == 0 { centerTime = t }
        if playhead == 0 { playhead = t }
        centerTick += 1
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
    }

    private func fileContaining(_ sec: Double) -> RecFile? {
        dayFiles.first { sec >= $0.secondsOfDay && sec < $0.endSecondsOfDay }
            ?? dayFiles.last { $0.secondsOfDay <= sec }
    }

    private func togglePlay() {
        if playing {
            player.pause()
            playing = false
            centerTime = playhead
        } else {
            play(at: centerTime)
            centerTick += 1
        }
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
