import Combine
import Darwin
import Foundation

/// 局域网接收端扫描。
///
/// 为什么不用广播：iOS 14 起发 UDP 广播/组播必须申请 multicast entitlement。
/// 这里改成对网段内每个地址做 UDP 单播探测（发 WHO，收 HERE），
/// 只需要「本地网络」权限，普通 App 就能用。
final class ReceiverScanner: ObservableObject {

    struct Found: Identifiable, Equatable {
        /// 用 IP 做 id
        let id: String
        let name: String
    }

    @Published private(set) var scanning = false
    @Published private(set) var found: [Found] = []
    @Published private(set) var hint = ""
    /// 扫描时正在探测的网段描述，例如 192.168.1.0/24
    @Published private(set) var subnet = ""

    var onLog: ((String) -> Void)?

    func scan(port: Int, sid: String) {
        guard !scanning else { return }
        scanning = true
        found = []
        hint = ""

        let room = sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSid = room.isEmpty ? LinkProtocol.defaultSid : room

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Self.perform(port: port, sid: finalSid)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanning = false
                self.subnet = outcome.subnet
                self.found = outcome.found
                self.hint = outcome.hint
                self.onLog?(outcome.log)
            }
        }
    }

    // MARK: - 实际扫描（阻塞，跑在后台队列）

    private static func perform(
        port: Int,
        sid: String
    ) -> (found: [Found], hint: String, subnet: String, log: String) {

        guard let interface = wifiInterface() else {
            return ([], "没有检测到 Wi-Fi 连接。请先连接与接收端相同的 Wi-Fi。", "",
                    "扫描中止：没有可用的局域网接口")
        }

        let targets = scanTargets(ip: interface.ip, mask: interface.mask)
        guard !targets.isEmpty else {
            return ([], "网段解析失败，请手动填写接收端 IP。", "",
                    "扫描中止：无法解析网段 \(interface.ip)/\(interface.mask)")
        }

        let subnetText = "\(interface.ip) · \(targets.count) 个地址"
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else {
            return ([], "无法创建网络连接。", subnetText, "扫描中止：socket 创建失败")
        }
        defer { close(sock) }

        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

        let probe = (try? JSONSerialization.data(withJSONObject: [
            "v": LinkProtocol.version,
            "t": LinkProtocol.tWho,
            "sid": sid,
            "name": "iPhone"
        ])) ?? Data()

        var sendFailures = 0
        for host in targets {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(clamping: port).bigEndian)
            address.sin_addr.s_addr = inet_addr(host)

            let sent = probe.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(sock, base, probe.count, 0, sa,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent < 0 { sendFailures += 1 }
        }

        var results: [Found] = []
        var seen = Set<String>()
        var buffer = [UInt8](repeating: 0, count: 600)
        let deadline = Date().addingTimeInterval(2.0)

        while Date() < deadline {
            var from = sockaddr_in()
            var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)

            let received = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &from) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(sock, base, raw.count, 0, sa, &fromLength)
                    }
                }
            }
            guard received > 0 else { continue }

            let data = Data(buffer[0..<received])
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (object["t"] as? String) == LinkProtocol.tHere else { continue }

            let ip = String(cString: inet_ntoa(from.sin_addr))
            guard !ip.isEmpty, !seen.contains(ip) else { continue }
            seen.insert(ip)

            let name = (object["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "接收端"
            results.append(Found(id: ip, name: name))
        }

        if !results.isEmpty {
            return (results, "", subnetText,
                    "扫描完成：发现 \(results.count) 台接收端")
        }

        // 一个包都发不出去，基本就是本地网络权限被拒
        if sendFailures == targets.count {
            return ([], "网络访问被拒绝。请到 设置 → 隐私与安全性 → 本地网络 里打开本 App 的开关，然后重新扫描。",
                    subnetText, "扫描失败：全部发送被拒绝（本地网络权限）")
        }

        return ([], "没找到接收端。请确认：Android 端已点「接收模式」、两台设备连同一个 Wi-Fi、房间码一致。若刚拒绝了权限弹窗，允许后再扫一次。",
                subnetText, "扫描完成：未发现接收端")
    }

    // MARK: - 网段计算

    private static func wifiInterface() -> (ip: String, mask: String)? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }

            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }

            // iOS 上 Wi-Fi 固定是 en0，蜂窝是 pdp_ip0，其它虚拟网卡一律跳过
            let name = String(cString: entry.pointee.ifa_name)
            guard name == "en0" else { continue }
            guard let maskAddress = entry.pointee.ifa_netmask else { continue }

            let ip = numericHost(address)
            let mask = numericHost(maskAddress)
            if !ip.isEmpty, !mask.isEmpty {
                return (ip, mask)
            }
        }
        return nil
    }

    private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = getnameinfo(address, socklen_t(address.pointee.sa_len),
                                 &buffer, socklen_t(buffer.count),
                                 nil, 0, NI_NUMERICHOST)
        guard status == 0 else { return "" }
        return String(cString: buffer)
    }

    private static func scanTargets(ip: String, mask: String) -> [String] {
        guard let ipValue = parseIPv4(ip), let maskValue = parseIPv4(mask) else { return [] }

        let network = ipValue & maskValue
        let broadcast = network | ~maskValue
        guard broadcast > network else { return [] }

        let hostCount = Int(broadcast - network &- 1)
        // 家庭/车载热点基本都是 /24（254 个地址）；超过 512 说明是 /23 以上的大网段，直接放弃
        guard hostCount > 0, hostCount <= 512 else { return [] }

        return (1...hostCount).map { formatIPv4(network &+ UInt32($0)) }
    }

    private static func parseIPv4(_ text: String) -> UInt32? {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    private static func formatIPv4(_ value: UInt32) -> String {
        var address = in_addr(s_addr: value.bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return ""
        }
        return String(cString: buffer)
    }
}
