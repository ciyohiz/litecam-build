import Foundation
import Network
import AVFoundation
import CoreMedia

/// 极简 RTSP 客户端：TCP 交织 RTP + H.264/H.265 解包 + AVSampleBufferDisplayLayer 渲染
final class RTSPClient: NSObject, ObservableObject {
    let layer = AVSampleBufferDisplayLayer()

    @Published var status = "未连接"
    @Published var errorText: String?
    @Published var activePath = "-"
    @Published var videoInfo = "-"
    @Published var fps = 0
    @Published var running = false
    @Published var log: [String] = []

    private let queue = DispatchQueue(label: "litect.rtsp")
    private var conn: NWConnection?
    private var rx = Data()
    private var cseq = 0
    private var pending: (Int, (Int, String, String) -> Void)?
    private var baseURL = ""
    private var sessionID = ""
    private var isH265 = false
    private var runningFlag = false

    // 多组合探测：路径 × 带不带 track × 传输方式
    private var host = ""
    private var attemptList: [(path: String, udp: Bool)] = []
    private var attemptIndex = 0
    private var playing = false
    private var udpListener: NWListener?
    private var udpConn: NWConnection?
    private var clientPort: UInt16 = 0
    private var currentPath = ""
    private var attemptToken = 0
    private var outcomes: [String] = []
    private var myIP = ""

    // 参数集
    private var paramSets: [Int: Data] = [:]
    private var format: CMFormatDescription?

    // 解包缓冲
    private var fuBuffer = Data()
    private var auBuffer = Data()
    private var auSize = 0
    private var gotKeyframe = false
    private var frames = 0
    private var fpsMark = Date()
    private var resText = "-"
    private var lastTs: UInt32 = 0
    private var lastRTPAt = Date()

    // MARK: - 对外接口

    private static let pathOrder = ["/livestream/12", "/liveRTSP/av1", "/liveRTSP/av2",
                                    "/liveRTSP/av3", "/liveRTSP/av4", "/liveRTSP/v1"]

    func start(host: String) {
        stop()
        log.removeAll()
        outcomes.removeAll()
        errorText = nil
        running = true
        runningFlag = true
        playing = false
        self.host = host
        layer.videoGravity = .resizeAspect
        attemptList = []
        attemptIndex = 0
        note("开始 \(host):554")
        registerClient { [weak self] in self?.nextAttempt() }
    }

    /// 设备热点里的 RTSP 服务必须先认到客户端 IP（官方 App 也这么干）：
    /// 未注册时 554 直接 RST，注册后才回 OPTIONS/DESCRIBE。
    private func registerClient(_ done: @escaping () -> Void) {
        let ip = Self.localWiFiAddress() ?? "0.0.0.0"
        myIP = ip
        note("本机 IP \(ip)")
        let dc = DeviceClient(host: host, connectKey: "", signEnabled: false)
        Task {
            var ok = false
            for sign in [false, true] {
                guard self.runningFlag else { return }
                do {
                    let r = try await dc.requestReply("client.cgi",
                                                      [("operation", "register"), ("ip", ip)],
                                                      sign: sign, timeout: 4)
                    self.note("client.cgi register → \(r.status) \(DeviceClient.brief(r.json, limit: 80))")
                    ok = true
                    break
                } catch {
                    self.note("client.cgi register 失败 \(error.localizedDescription)")
                }
            }
            guard self.runningFlag else { return }
            guard ok else {
                self.fail("连不上 \(self.host) 的 CGI，手机是否已连上记录仪热点？")
                return
            }
            self.buildAttempts()
            done()
        }
    }

    /// 先 DESCRIBE 拿到真实 track 地址，再按「UDP → TCP」各试一次。
    private func buildAttempts() {
        attemptList = Self.pathOrder.flatMap { p in
            [(path: p, udp: true), (path: p, udp: false)]
        }
        attemptIndex = 0
    }

    private static func localWiFiAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            let addr = ptr.pointee.ifa_addr
            if let addr, (flags & IFF_UP) == IFF_UP, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ptr.pointee.ifa_name)
                if name == "en0" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                   &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        address = String(cString: hostname)
                    }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return address
    }

    private func nextAttempt() {
        guard runningFlag else { return }
        guard attemptIndex < attemptList.count else {
            fail("所有 RTSP 组合都失败（已试 \(attemptList.count) 种）")
            return
        }
        let a = attemptList[attemptIndex]
        attemptIndex += 1
        attemptToken += 1
        let token = attemptToken
        currentPath = a.path
        DispatchQueue.main.async { self.activePath = a.path }
        setStatus("连接 \(a.path) [\(a.udp ? "UDP" : "TCP")]")
        note("尝试 \(a.path) [\(a.udp ? "UDP" : "TCP")]")

        conn?.cancel()
        conn = nil
        rx.removeAll()
        sessionID = ""
        pending = nil
        closeUDP()

        let c = NWConnection(host: NWEndpoint.Host(host), port: 554, using: .tcp)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self, self.runningFlag, self.attemptToken == token else { return }
            switch st {
            case .ready:
                self.options { [weak self] in
                    guard let self, self.runningFlag, self.attemptToken == token else { return }
                    self.describe(path: a.path) { [weak self] code, sdp in
                        guard let self, self.runningFlag, self.attemptToken == token else { return }
                        guard code == 200, !sdp.isEmpty, self.parseSDP(sdp) else {
                            self.note("DESCRIBE \(a.path) → \(code)")
                            self.outcomes.append("\(a.path) DESCRIBE \(code)")
                            self.nextAttempt()
                            return
                        }
                        self.note("DESCRIBE \(a.path) 200，SDP \(sdp.count) 字节")
                        self.setup(udp: a.udp)
                    }
                }
            case .failed(let e):
                self.note("TCP 失败：\(e.localizedDescription)")
                self.nextAttempt()
            case .waiting:
                break
            default:
                break
            }
        }
        c.start(queue: queue)
        receiveLoop(token: token)
    }

    /// OPTIONS 探一下服务器实现，日志里能看 Server/Public
    private func options(_ done: @escaping () -> Void) {
        request("OPTIONS rtsp://\(host):554 RTSP/1.0\r\n") { [weak self] code, head, _ in
            guard let self, self.runningFlag else { return }
            let server = self.headerValue(head, "server") ?? "-"
            let pub = self.headerValue(head, "public") ?? "-"
            self.note("OPTIONS → \(code) Server=\(server) Public=\(pub)")
            done()
        }
    }

    func stop() {
        runningFlag = false
        running = false
        playing = false
        attemptToken += 1
        pending = nil
        rx.removeAll()
        closeUDP()
        conn?.cancel()
        conn = nil
        attemptList.removeAll()
        attemptIndex = 0
        sessionID = ""
        paramSets.removeAll()
        format = nil
        fuBuffer.removeAll()
        auBuffer.removeAll()
        auSize = 0
        gotKeyframe = false
        status = "已停止"
    }

    private func setStatus(_ s: String) {
        DispatchQueue.main.async { self.status = s }
    }

    private func note(_ s: String) {
        DispatchQueue.main.async {
            self.log.append(s)
            if self.log.count > 80 { self.log.removeFirst(self.log.count - 80) }
        }
    }

    private func fail(_ s: String) {
        DispatchQueue.main.async {
            self.errorText = s
            self.status = s
            self.running = false
        }
        note("汇总：" + outcomes.suffix(8).joined(separator: " | "))
        note(s)
        runningFlag = false
        conn?.cancel()
    }

    // MARK: - RTSP 握手

    private func describe(path: String, done: @escaping (Int, String) -> Void) {
        baseURL = "rtsp://\(host):554\(path)"
        request("DESCRIBE \(baseURL) RTSP/1.0\r\nAccept: application/sdp\r\n") { code, _, body in done(code, body) }
    }

    private func request(_ head: String, _ done: @escaping (Int, String, String) -> Void) {
        cseq += 1
        let seq = cseq
        let body = head + "CSeq: \(seq)\r\nUser-Agent: Lavf58.76.100\r\n\r\n"
        pending = (seq, done)
        guard let d = body.data(using: .utf8), let c = conn else {
            done(-1, "", "")
            return
        }
        c.send(content: d, completion: .contentProcessed { _ in })
        let token = attemptToken
        queue.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.attemptToken == token,
                  let p = self.pending, p.0 == seq else { return }
            self.pending = nil
            self.note("CSeq \(seq) 超时")
            done(-2, "", "")
        }
    }

    private func setup(udp: Bool) {
        let trackURL = exactTrackURL(path: currentPath)
        setStatus("SETUP \(udp ? "UDP" : "TCP")")
        note("SETUP \(trackURL) [\(udp ? "UDP" : "TCP")]")

        var transport = ""
        if udp {
            clientPort = 6000 + UInt16((attemptIndex * 2) % 200)
            openUDP(port: clientPort)
            transport = "RTP/AVP;unicast;client_port=\(clientPort)-\(clientPort + 1)"
        } else {
            transport = "RTP/AVP/TCP;unicast;interleaved=0-1"
        }

        request("SETUP \(trackURL) RTSP/1.0\r\nTransport: \(transport)\r\n",
                { [weak self] code, head, _ in
            guard let self, self.runningFlag else { return }
            let firstLine = head.components(separatedBy: "\r\n").first ?? ""
            self.note("SETUP → \(code) \(firstLine)")
            guard code == 200 else {
                self.outcomes.append("\(self.currentPath) SETUP \(code)")
                self.nextAttempt()
                return
            }
            if let s = self.headerValue(head, "session") {
                self.sessionID = s.split(separator: ";").first.map { String($0) } ?? s
            }
            if self.sessionID.isEmpty {
                self.outcomes.append("\(self.currentPath) SETUP 无 Session 头")
                self.nextAttempt()
                return
            }
            if udp, let t = self.headerValue(head, "transport"),
               let r = t.range(of: "server_port=") {
                let part = t[r.upperBound...].split(separator: "-").first.map(String.init) ?? "?"
                self.note("设备 RTP 端口 \(part)")
            }
            self.play()
        })
    }

    /// 实测（DR1400_A01 fw2.2.94）：SETUP 必须**原样**用 SDP 里的 a=control，
    /// 包含那个双斜杠 `.../livestream/12//track1`；改成单斜杠会回 461 Unsupported Transport。
    private func exactTrackURL(path: String) -> String {
        let control = trackControl.trimmingCharacters(in: .whitespacesAndNewlines)
        if control.lowercased().hasPrefix("rtsp://") { return control }
        if control.isEmpty { return "rtsp://\(host):554\(path)" }
        if control.hasPrefix("/") { return "rtsp://\(host):554" + control }
        return "rtsp://\(host):554\(path)/" + control
    }

    // MARK: - UDP RTP 接收

    private func openUDP(port: UInt16) {
        closeUDP()
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.udp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.any), port: p)
        guard let l = try? NWListener(using: params) else {
            note("UDP 监听 \(port) 创建失败")
            return
        }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { c.cancel(); return }
            self.udpConn = c
            c.start(queue: self.queue)
            self.udpReceive(c)
        }
        l.stateUpdateHandler = { [weak self] st in
            if case .failed(let e) = st { self?.note("UDP 失败 \(e.localizedDescription)") }
        }
        l.start(queue: queue)
        udpListener = l
        note("UDP 监听 \(port)")
    }

    private func udpReceive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.runningFlag else { return }
            if let d = data, !d.isEmpty { self.handleRTP(d) }
            if error != nil { return }
            self.udpReceive(c)
        }
    }

    private func closeUDP() {
        udpConn?.cancel()
        udpConn = nil
        udpListener?.cancel()
        udpListener = nil
    }

    private func play() {
        setStatus("PLAY")
        note("PLAY session=\(sessionID)")
        let playURL = exactTrackURL(path: currentPath)
        request("PLAY \(playURL) RTSP/1.0\r\nSession: \(sessionID)\r\nRange: npt=0.000-\r\n",
                { [weak self] code, _, _ in
            guard let self, self.runningFlag else { return }
            guard code == 200 else {
                self.outcomes.append("\(self.currentPath) PLAY \(code)")
                self.note("PLAY 失败 \(code)")
                self.nextAttempt()
                return
            }
            self.playing = true
            self.lastRTPAt = Date()
            DispatchQueue.main.async {
                self.status = "播放中 \(self.activePath)"
                self.running = true
            }
            self.note("播放中")
            // 实测结论：这台机器的推流窗口是「register 后约 7 秒」，到点就整条 RTSP 服务停摆，
            // 只有重新 client.cgi register 才能续上（每 4 秒 rein 一次实测可无限续流）。
            self.startHeartbeat(token: self.attemptToken)
            self.watchStall(token: self.attemptToken)
        })
    }

    /// 每 3 秒重新 register 一次，续住推流窗口
    private func startHeartbeat(token: Int) {
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.runningFlag, self.attemptToken == token, self.playing else { return }
            let ip = self.myIP.isEmpty ? "0.0.0.0" : self.myIP
            let host = self.host
            let dc = DeviceClient(host: host, connectKey: "", signEnabled: false)
            Task {
                do {
                    _ = try await dc.requestReply("client.cgi",
                                                  [("operation", "register"), ("ip", ip)],
                                                  sign: false, timeout: 3)
                } catch {
                    self.note("续流 register 失败 \(error.localizedDescription)")
                }
            }
            self.startHeartbeat(token: token)
        }
    }

    private func watchStall(token: Int) {
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.runningFlag, self.attemptToken == token, self.playing else { return }
            if Date().timeIntervalSince(self.lastRTPAt) > 10 {
                self.note("10 秒没有 RTP，拆旧会话重新握手")
                self.hardRestart(token: token)
                return
            }
            self.watchStall(token: token)
        }
    }

    /// 停流后必须先把旧连接拆干净：设备只服务一条会话，旧 socket 不关掉，新连接一个字节都不回。
    private func hardRestart(token: Int) {
        playing = false
        if let c = conn, !sessionID.isEmpty {
            let msg = "TEARDOWN rtsp://\(host):554\(currentPath) RTSP/1.0\r\nCSeq: 9500\r\n"
                + "Session: \(sessionID)\r\n\r\n"
            c.send(content: Data(msg.utf8), completion: .contentProcessed { _ in })
        }
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.runningFlag, self.attemptToken == token else { return }
            self.closeUDP()
            self.conn?.cancel()
            self.conn = nil
            self.sessionID = ""
            self.rx.removeAll()
            self.pending = nil
            self.attemptIndex = max(0, self.attemptIndex - 1)
            self.queue.asyncAfter(deadline: .now() + 0.5) {
                guard self.runningFlag, self.attemptToken == token else { return }
                self.nextAttempt()
            }
        }
    }

    private var trackControl = ""

    // MARK: - SDP

    private func parseSDP(_ sdp: String) -> Bool {
        let lines = sdp.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var payloadType = "96"
        var codec = ""
        var fmtp = ""
        trackControl = ""

        for l in lines {
            if l.hasPrefix("m=video") {
                let parts = l.components(separatedBy: " ")
                if let last = parts.last { payloadType = last }
            } else if l.hasPrefix("a=rtpmap:") {
                let v = String(l.dropFirst("a=rtpmap:".count))
                let seg = v.components(separatedBy: " ")
                if seg.count >= 2, seg[0] == payloadType {
                    codec = seg[1].uppercased()
                }
            } else if l.hasPrefix("a=fmtp:") {
                let v = String(l.dropFirst("a=fmtp:".count))
                if v.hasPrefix(payloadType + " ") || v.hasPrefix(payloadType) {
                    fmtp = v
                }
            } else if l.hasPrefix("a=control:") {
                trackControl = String(l.dropFirst("a=control:".count))
            }
        }

        isH265 = codec.contains("H265") || codec.contains("HEVC")
        let codecName = isH265 ? "H.265" : "H.264"
        DispatchQueue.main.async { self.videoInfo = codecName }

        // 参数集
        if let range = fmtp.range(of: "sprop-") {
            let sprop = String(fmtp[range.lowerBound...])
            for item in sprop.components(separatedBy: ";") {
                let kv = item.components(separatedBy: "=")
                guard kv.count == 2 else { continue }
                let key = kv[0].trimmingCharacters(in: .whitespaces)
                let val = kv[1].trimmingCharacters(in: .whitespaces)
                switch key {
                case "sprop-parameter-sets":
                    for part in val.split(separator: ",") {
                        guard let d = Data(base64Encoded: String(part)) else { continue }
                        let nalType = isH265 ? Int((d.first ?? 0) >> 1) & 0x3F : Int((d.first ?? 0) & 0x1F)
                        paramSets[nalType] = d
                    }
                case "sprop-vps":
                    if let d = Data(base64Encoded: val) { paramSets[32] = d }
                case "sprop-sps":
                    if let d = Data(base64Encoded: val) { paramSets[33] = d }
                case "sprop-pps":
                    if let d = Data(base64Encoded: val) { paramSets[34] = d }
                default:
                    break
                }
            }
            rebuildFormat()
        } else {
            note("SDP 无 sprop，从码流里取参数集")
        }
        note("SDP: \(codecName) control=\(trackControl)")
        return !codec.isEmpty
    }

    private func rebuildFormat() {
        let sets: [Data]
        if isH265 {
            guard let v = paramSets[32], let s = paramSets[33], let pp = paramSets[34] else { return }
            sets = [v, s, pp]
        } else {
            guard let s = paramSets[7], let pp = paramSets[8] else { return }
            sets = [s, pp]
        }
        let storage = sets.map { UnsafeMutablePointer<UInt8>.allocate(capacity: $0.count) }
        for (i, s) in sets.enumerated() {
            s.copyBytes(to: storage[i], count: s.count)
        }
        defer { storage.forEach { $0.deallocate() } }
        let ptrs = storage.map { UnsafePointer<UInt8>($0) }
        var sizes = sets.map { $0.count }
        var f: CMFormatDescription?

        if isH265 {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                                                               parameterSetCount: ptrs.count,
                                                               parameterSetPointers: ptrs,
                                                               parameterSetSizes: &sizes,
                                                               nalUnitHeaderLength: 4,
                                                               extensions: nil,
                                                               formatDescriptionOut: &f)
        } else {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                                                               parameterSetCount: ptrs.count,
                                                               parameterSetPointers: ptrs,
                                                               parameterSetSizes: &sizes,
                                                               nalUnitHeaderLength: 4,
                                                               formatDescriptionOut: &f)
        }
        if let f {
            format = f
            let dim = CMVideoFormatDescriptionGetDimensions(f)
            DispatchQueue.main.async { self.resText = "\(dim.width)x\(dim.height)" }
            note("分辨率 \(dim.width)x\(dim.height)")
        }
    }

    // MARK: - 接收

    private func receiveLoop(token: Int) {
        guard runningFlag, attemptToken == token, let c = conn else { return }
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, self.runningFlag, self.attemptToken == token else { return }
            if let d = data, !d.isEmpty {
                self.rx.append(d)
                self.drain()
            }
            if let e = error {
                if self.playing {
                    self.note("控制通道中断（\(e.localizedDescription)），继续收 RTP")
                } else {
                    self.note("连接中断：\(e.localizedDescription)")
                    self.nextAttempt()
                }
                return
            }
            if done {
                self.note("控制通道被关闭，画面继续")
                if self.pending != nil {
                    self.pending = nil
                    if !self.playing { self.nextAttempt() }
                }
                return
            }
            self.receiveLoop(token: token)
        }
    }

    private func drain() {
        while runningFlag {
            guard !rx.isEmpty else { return }
            if rx[rx.startIndex] == 0x24 {          // '$' 交织帧
                guard rx.count >= 4 else { return }
                let i = rx.startIndex
                let len = Int(rx[i + 2]) << 8 | Int(rx[i + 3])
                guard rx.count >= 4 + len else { return }
                let pkt = rx.subdata(in: i + 4..<i + 4 + len)
                rx = Data(rx.dropFirst(4 + len))
                handleRTP(pkt)
                continue
            }
            let sep = Data("\r\n\r\n".utf8)
            guard let r = rx.range(of: sep) else { return }
            let head = String(decoding: rx.subdata(in: rx.startIndex..<r.lowerBound), as: UTF8.self)
            let clen = Int(headerValue(head, "content-length") ?? "0") ?? 0
            let total = r.upperBound + clen
            guard total <= rx.endIndex else { return }
            let body = rx.subdata(in: r.upperBound..<total)
            rx = Data(rx.dropFirst(rx.startIndex.distance(to: total)))

            let first = head.components(separatedBy: "\r\n").first ?? ""
            let code = statusCode(first)
            let cseqStr = headerValue(head, "cseq") ?? ""
            let gotCseq = Int(cseqStr.trimmingCharacters(in: .whitespaces)) ?? -1
            if let p = pending, p.0 == gotCseq {
                pending = nil
                p.1(code, head, String(decoding: body, as: UTF8.self))
            }
        }
    }

    private func statusCode(_ line: String) -> Int {
        let parts = line.components(separatedBy: " ")
        if parts.count >= 2, let c = Int(parts[1]) { return c }
        return -1
    }

    private func headerValue(_ head: String, _ name: String) -> String? {
        for l in head.components(separatedBy: "\r\n") {
            let kv = l.components(separatedBy: ":")
            if kv.count >= 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == name {
                return kv.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: - RTP

    private func handleRTP(_ pkt: Data) {
        lastRTPAt = Date()
        guard pkt.count > 12 else { return }
        let i = pkt.startIndex
        let marker = (pkt[i + 1] & 0x80) != 0
        let ts = (UInt32(pkt[i + 4]) << 24) | (UInt32(pkt[i + 5]) << 16) | (UInt32(pkt[i + 6]) << 8) | UInt32(pkt[i + 7])
        var off = 12 + Int(pkt[i] & 0x0F) * 4
        if (pkt[i] & 0x10) != 0, off + 4 <= pkt.count {
            let extLen = Int(pkt[i + off + 2]) << 8 | Int(pkt[i + off + 3])
            off += 4 + extLen * 4
        }
        guard off < pkt.count else { return }
        let payload = pkt.subdata(in: i + off..<pkt.endIndex)
        if ts != lastTs {
            if auSize > 0 { flushAU(lastTs) }
            lastTs = ts
        }
        if isH265 { depackH265(payload) } else { depackH264(payload) }
        if marker && auSize > 0 { flushAU(ts) }
    }

    private func appendNAL(_ nal: Data) {
        guard let first = nal.first else { return }
        if isH265 {
            let t = Int((first >> 1) & 0x3F)
            if t == 32 || t == 33 || t == 34 {
                paramSets[t] = nal
                if format == nil { rebuildFormat() }
            }
            if t >= 16 && t <= 21 { gotKeyframe = true }
        } else {
            let t = Int(first & 0x1F)
            if t == 7 || t == 8 {
                paramSets[t] = nal
                if format == nil { rebuildFormat() }
            }
            if t == 5 { gotKeyframe = true }
        }
        var len = UInt32(nal.count).bigEndian
        auBuffer.append(Data(bytes: &len, count: 4))
        auBuffer.append(nal)
        auSize += 1
    }

    private func depackH264(_ p: Data) {
        guard let b0 = p.first else { return }
        let t = Int(b0 & 0x1F)
        let i = p.startIndex
        if t >= 1 && t <= 23 {
            appendNAL(p)
        } else if t == 24 {
            var k = i + 1
            while k + 2 <= p.endIndex {
                let sz = Int(p[k]) << 8 | Int(p[k + 1])
                k += 2
                if k + sz > p.endIndex { break }
                appendNAL(p.subdata(in: k..<k + sz))
                k += sz
            }
        } else if t == 28 {
            guard p.count > 2 else { return }
            let b1 = p[i + 1]
            let start = (b1 & 0x80) != 0
            let end = (b1 & 0x40) != 0
            let hdr = (b0 & 0xE0) | (b1 & 0x1F)
            if start { fuBuffer = Data([hdr]) }
            fuBuffer.append(p.subdata(in: i + 2..<p.endIndex))
            if end {
                let nal = fuBuffer
                fuBuffer = Data()
                appendNAL(nal)
            }
        }
    }

    private func depackH265(_ p: Data) {
        guard p.count > 2 else { return }
        let i = p.startIndex
        let b0 = p[i]
        let t = Int((b0 >> 1) & 0x3F)
        if t <= 47 {
            appendNAL(p)
        } else if t == 48 {
            var k = i + 2
            while k + 2 <= p.endIndex {
                let sz = Int(p[k]) << 8 | Int(p[k + 1])
                k += 2
                if k + sz > p.endIndex { break }
                appendNAL(p.subdata(in: k..<k + sz))
                k += sz
            }
        } else if t == 49 {
            let b1 = p[i + 1]
            let b2 = p[i + 2]
            let start = (b2 & 0x80) != 0
            let end = (b2 & 0x40) != 0
            let fuType = b2 & 0x3F
            if start {
                fuBuffer = Data([(b0 & 0x81) | (fuType << 1), b1])
            }
            fuBuffer.append(p.subdata(in: i + 3..<p.endIndex))
            if end {
                let nal = fuBuffer
                fuBuffer = Data()
                appendNAL(nal)
            }
        }
    }

    private func flushAU(_ ts: UInt32) {
        defer {
            auBuffer = Data()
            auSize = 0
        }
        guard auSize > 0, gotKeyframe, let fmt = format, !auBuffer.isEmpty else { return }

        let len = auBuffer.count
        let mem = malloc(len)
        guard let mem else { return }
        auBuffer.copyBytes(to: mem.assumingMemoryBound(to: UInt8.self), count: len)

        var bb: CMBlockBuffer?
        let st = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                    memoryBlock: mem,
                                                    blockLength: len,
                                                    blockAllocator: kCFAllocatorMalloc,
                                                    customBlockSource: nil,
                                                    offsetToData: 0,
                                                    dataLength: len,
                                                    flags: 0,
                                                    blockBufferOut: &bb)
        guard st == noErr, let bb else { free(mem); return }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(ts), timescale: 90000),
                                        decodeTimeStamp: .invalid)
        var size = len
        var sb: CMSampleBuffer?
        let st2 = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                            dataBuffer: bb,
                                            formatDescription: fmt,
                                            sampleCount: 1,
                                            sampleTimingEntryCount: 1,
                                            sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1,
                                            sampleSizeArray: &size,
                                            sampleBufferOut: &sb)
        guard st2 == noErr, let sb else { return }
        CMSetAttachment(sb, key: kCMSampleAttachmentKey_DisplayImmediately,
                        value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)

        DispatchQueue.main.async {
            if self.layer.status == .failed { self.layer.flush() }
            self.layer.enqueue(sb)
            self.frames += 1
            let now = Date()
            if now.timeIntervalSince(self.fpsMark) >= 1 {
                self.fps = self.frames
                self.frames = 0
                self.fpsMark = now
                self.videoInfo = "\(self.isH265 ? "H.265" : "H.264") \(self.resText) \(self.fps)fps"
            }
        }
    }
}
