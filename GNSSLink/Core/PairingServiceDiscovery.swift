import Foundation

/// 本机远程配对服务的 Bonjour 发现。
///
/// 定位注入要先知道三件事：服务端口、服务标识、设备校验标签。
/// 这三样都藏在 iPhone 自己广播的 mDNS 记录里：
///
///     _remotepairing-pairable-host._tcp
///
/// TXT 记录里带 `identifier`（服务标识）和 `authTag`（设备校验标签），
/// 后者是 alt_irk 对服务标识的 HMAC，Rust 侧会用配对的 alt_irk 反算校验，
/// 确认「发现到的这台设备」就是「配对的那台设备」，防止连错机器。
///
/// 注意：这个服务只能通过隧道（10.7.0.1）看到。直连 127.0.0.1 会让
/// remotepairingd 死锁，必须重启开发者模式才能恢复，所以这里刻意不提供回环兜底。
final class PairingServiceDiscovery: NSObject, ObservableObject {

    struct Endpoint {
        let host: String
        let port: UInt16
        let identifier: String
        let authTag: String
    }

    enum DiscoveryError: LocalizedError {
        case notFound
        case missingTXT
        case timedOut

        var errorDescription: String? {
            switch self {
            case .notFound:
                return "找不到本机配对服务。请确认回环隧道已连接（LocalDevVPN 等）"
            case .missingTXT:
                return "服务记录缺少必要字段，请重新配对"
            case .timedOut:
                return "发现超时，请检查隧道是否连接、是否在 Wi-Fi 下"
            }
        }
    }

    @Published private(set) var searching = false
    @Published private(set) var hint = ""

    /// 隧道对端地址。LocalDevVPN 与绝大多数回环工具都是 10.7.0.1
    var targetHost = "10.7.0.1"

    private var browser: NetServiceBrowser?
    private var pending: [NetService] = []
    private var completion: ((Result<Endpoint, Error>) -> Void)?
    private var timer: Timer?
    private var resolved = false

    private static let serviceType = "_remotepairing-pairable-host._tcp."

    /// 开始发现。15 秒内找不到就报超时。
    func discover(timeout: TimeInterval = 15,
                 completion: @escaping (Result<Endpoint, Error>) -> Void) {
        stop()
        resolved = false
        self.completion = completion
        searching = true
        hint = ""

        let browser = NetServiceBrowser()
        browser.delegate = self
        self.browser = browser
        browser.searchForServices(ofType: Self.serviceType, inDomain: "local.")

        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            self?.finish(.failure(DiscoveryError.timedOut))
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        browser?.stop()
        browser?.delegate = nil
        browser = nil
        pending.forEach { $0.stop() }
        pending.removeAll()
        searching = false
    }

    private func finish(_ result: Result<Endpoint, Error>) {
        guard !resolved else { return }
        resolved = true
        searching = false
        stop()

        switch result {
        case .success:
            hint = ""
        case .failure(let error):
            hint = error.localizedDescription
        }
        completion?(result)
        completion = nil
    }

    /// 从 TXT 记录里取字段。NetService 的 TXT 是原始字节，需要自己解成字典。
    private static func textRecord(_ service: NetService) -> [String: String] {
        guard let data = service.txtRecordData() else { return [:] }
        return NetService.dictionary(fromTXTRecord: data).compactMapValues {
            String(data: $0, encoding: .utf8)
        }
    }

    /// 优先取隧道网段内的地址。Bonjour 也可能广播 USB / Wi-Fi 侧地址，
    /// 那些地址能建立 TCP 但会被拒绝配对验证，必须过滤掉。
    private static func pickHost(_ service: NetService, fallback: String) -> String {
        guard let addresses = service.addresses else { return fallback }

        var candidates: [String] = []
        for address in addresses {
            address.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                let socketAddress = base.assumingMemoryBound(to: sockaddr.self)
                guard socketAddress.pointee.sa_family == sa_family_t(AF_INET) else { return }

                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let status = getnameinfo(socketAddress,
                                         socklen_t(address.count),
                                         &host, socklen_t(host.count),
                                         nil, 0, NI_NUMERICHOST)
                if status == 0 {
                    let text = String(cString: host)
                    if !text.isEmpty { candidates.append(text) }
                }
            }
        }

        // 10.7.0.x 是回环工具的固定网段，优先级最高
        if let preferred = candidates.first(where: { $0.hasPrefix("10.7.0.") }) {
            return preferred
        }
        return candidates.first ?? fallback
    }
}

// MARK: - NetServiceBrowserDelegate

extension PairingServiceDiscovery: NetServiceBrowserDelegate {

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didFind service: NetService,
                           moreComing: Bool) {
        pending.append(service)
        service.delegate = self
        service.resolve(withTimeout: 8)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didNotSearch errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        finish(.failure(NSError(
            domain: "GNSSLinkDiscovery",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: "无法搜索服务（错误 \(code)）"]
        )))
    }

    func netServiceBrowserDidStopSearch(_ browser: NetServiceBrowser) {
        // 正常停止不处理，交给 timer 或 didFind 收尾
    }
}

// MARK: - NetServiceDelegate

extension PairingServiceDiscovery: NetServiceDelegate {

    func netServiceDidResolveAddress(_ sender: NetService) {
        let text = Self.textRecord(sender)
        guard let identifier = text["identifier"], !identifier.isEmpty,
              let authTag = text["authTag"], !authTag.isEmpty else {
            // 可能是别的开发工具广播的服务，继续等正确的那个
            return
        }

        let host = Self.pickHost(sender, fallback: targetHost)
        let port = UInt16(clamping: sender.port)

        finish(.success(Endpoint(
            host: host,
            port: port,
            identifier: identifier,
            authTag: authTag
        )))
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // 单个服务解析失败不影响其它候选，继续等
    }
}
