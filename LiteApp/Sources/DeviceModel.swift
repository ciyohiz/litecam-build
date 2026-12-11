import Foundation
import Combine

/// 连接参数全部固化在这里，不再暴露给界面
@MainActor
final class DeviceModel: ObservableObject {
    let host = "192.168.0.1"
    let connectKey = ""
    let signEnabled = false

    @Published var status: String = "未连接"
    @Published var connected = false
    @Published var sdState = "-"
    @Published var log: [String] = []

    func client(sign: Bool? = nil) -> DeviceClient {
        DeviceClient(host: host, connectKey: connectKey, signEnabled: sign ?? signEnabled)
    }

    func append(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("[\(f.string(from: Date()))] \(s)")
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    func connect() async {
        status = "连接中…"
        do {
            let json = try await client(sign: false).request("getdeviceattr.cgi", [], sign: false, timeout: 5)
            connected = true
            status = "已连接 \(host)"
            append("设备在线 \(summary(json))")
            await refreshSD()
        } catch {
            connected = false
            status = "连不上 \(host)，手机是否连了记录仪 Wi-Fi？"
            append("连接失败：\(error.localizedDescription)")
        }
    }

    /// SD 卡状态（SDNONE = 没插卡）
    func refreshSD() async {
        do {
            let json = try await client(sign: false).request("getsdstate.cgi", [], sign: false)
            let inner = DeviceClient.value(json, ["Result"]) ?? json
            sdState = DeviceClient.stringValue(inner, ["sdstate"]) ?? "-"
            append("SD 状态：\(sdState)")
        } catch {
            append("SD 状态读取失败：\(error.localizedDescription)")
        }
    }

    private func summary(_ json: Any) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            return s.count > 300 ? String(s.prefix(300)) + "…" : s
        }
        return String(describing: json)
    }
}
