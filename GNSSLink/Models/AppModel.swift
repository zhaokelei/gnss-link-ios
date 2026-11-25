import Combine
import CoreLocation
import Foundation

struct LogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let text: String

    var timestamp: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: time)
    }
}

/// 全局状态机：把定位、链路、保活三块拼起来，并把结果喂给 SwiftUI。
final class AppModel: ObservableObject {

    // MARK: - 可配置项（持久化）

    @Published var host: String { didSet { defaults.set(host, forKey: Key.host) } }
    @Published var port: Int { didSet { defaults.set(port, forKey: Key.port) } }
    @Published var sid: String { didSet { defaults.set(sid, forKey: Key.sid) } }
    @Published var localPort: Int { didSet { defaults.set(localPort, forKey: Key.localPort) } }
    @Published var keepAudioOn: Bool { didSet { defaults.set(keepAudioOn, forKey: Key.keepAudio) } }

    // MARK: - 运行状态

    @Published private(set) var running = false
    @Published private(set) var online = false
    @Published private(set) var lat = 0.0
    @Published private(set) var lon = 0.0
    @Published private(set) var accuracy = 0.0
    @Published private(set) var altitude = 0.0
    @Published private(set) var speed = 0.0
    @Published private(set) var bearing = 0.0
    @Published private(set) var fixCount = 0
    @Published private(set) var txCount = 0
    @Published private(set) var rxCount = 0
    @Published private(set) var rttMs = -1
    @Published private(set) var fixAgeMs: Int64 = -1
    @Published private(set) var rateHz = 0
    @Published private(set) var authStatus: CLAuthorizationStatus = .notDetermined

    @Published private(set) var logs: [LogEntry] = []

    // MARK: - 依赖

    private let defaults = UserDefaults.standard
    private let link = UdpLink()
    private let engine = LocationEngine()
    private let audio = KeepAliveAudio()

    private var refreshTimer: Timer?
    private var lastFixDate: Date?
    private var lastBaseAgeMs: Int64 = 0
    private var lastRateCount = 0

    private enum Key {
        static let host = "gnsslink.host"
        static let port = "gnsslink.port"
        static let sid = "gnsslink.sid"
        static let localPort = "gnsslink.localPort"
        static let keepAudio = "gnsslink.keepAudio"
    }

    // MARK: - 初始化

    init() {
        let environment = ProcessInfo.processInfo.environment

        // 允许用环境变量预填接收端地址，CI 截图时用得上
        host = environment["GNSSLINK_HOST"] ?? defaults.string(forKey: Key.host) ?? ""

        let savedPort = defaults.integer(forKey: Key.port)
        port = savedPort == 0 ? LinkProtocol.defaultPort : savedPort

        let savedLocalPort = defaults.integer(forKey: Key.localPort)
        localPort = savedLocalPort == 0 ? LinkProtocol.defaultLocalPort : savedLocalPort

        sid = defaults.string(forKey: Key.sid) ?? LinkProtocol.defaultSid

        if let audioFlag = defaults.object(forKey: Key.keepAudio) as? Bool {
            keepAudioOn = audioFlag
        } else {
            keepAudioOn = true
        }

        wire()
    }

    private func wire() {
        link.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        link.onOnlineChanged = { [weak self] value in
            DispatchQueue.main.async { self?.online = value }
        }
        link.onRtt = { [weak self] value in
            DispatchQueue.main.async { self?.rttMs = value }
        }
        link.onReceive = { [weak self] in
            DispatchQueue.main.async { self?.rxCount += 1 }
        }

        engine.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        engine.onAuthorization = { [weak self] status in
            DispatchQueue.main.async { self?.authStatus = status }
        }
        engine.onLocation = { [weak self] location in
            DispatchQueue.main.async { self?.handle(location) }
        }

        audio.onLog = { [weak self] message in
            self?.appendLog(message)
        }
    }

    // MARK: - 控制

    func start() {
        guard !running else { return }

        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            appendLog("请先填写接收端 IP")
            return
        }
        guard (1...65535).contains(port) else {
            appendLog("端口不合法：\(port)")
            return
        }

        let room = sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSid = room.isEmpty ? LinkProtocol.defaultSid : room
        if room.isEmpty { sid = finalSid }

        running = true
        online = false
        txCount = 0
        rxCount = 0
        fixCount = 0
        rttMs = -1
        rateHz = 0
        lastRateCount = 0

        guard link.start(host: address, port: port, sid: finalSid, localPort: localPort) else {
            running = false
            return
        }

        engine.start()
        if keepAudioOn { audio.start() }

        startRefreshTimer()
        appendLog("开始共享定位")
    }

    func stop() {
        guard running else { return }
        running = false

        // 先停定位，避免停止过程中还有新帧进入发送队列
        engine.stop()
        link.stop()
        audio.stop()

        refreshTimer?.invalidate()
        refreshTimer = nil

        online = false
        rateHz = 0
        appendLog("已停止共享")
    }

    func toggle() {
        if running {
            stop()
        } else {
            start()
        }
    }

    /// 供外部（如前后台切换）写入一条日志
    func note(_ text: String) {
        appendLog(text)
    }

    func requestAlwaysAuthorization() {
        engine.requestAlwaysUpgrade()
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - 定位回调

    private func handle(_ location: CLLocation) {
        guard running else { return }

        let frame = LocationFrame(location: location)
        lat = frame.lat
        lon = frame.lon
        accuracy = frame.accuracy
        altitude = frame.altitude
        speed = frame.speed
        bearing = frame.bearing
        fixCount += 1

        lastFixDate = Date()
        lastBaseAgeMs = frame.srcAgeMs
        fixAgeMs = frame.srcAgeMs

        if link.send(frame) {
            txCount += 1
        }
    }

    // MARK: - 每秒刷新派生指标

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func refresh() {
        guard running else { return }

        rateHz = fixCount - lastRateCount
        lastRateCount = fixCount

        if let last = lastFixDate {
            let elapsed = Int64(Date().timeIntervalSince(last) * 1000)
            fixAgeMs = lastBaseAgeMs + elapsed
        }
    }

    // MARK: - 日志

    private func appendLog(_ text: String) {
        DispatchQueue.main.async {
            self.logs.append(LogEntry(time: Date(), text: text))
            if self.logs.count > 120 {
                self.logs.removeFirst(self.logs.count - 120)
            }
        }
    }

    // MARK: - 展示辅助

    var statusText: String {
        if !running { return "未启动" }
        if online { return "已连接" }
        return "等待接收端"
    }

    var coordinateText: String {
        guard fixCount > 0 else { return "--.-------, ---.-------" }
        return String(format: "%.7f, %.7f", lat, lon)
    }

    var authText: String {
        switch authStatus {
        case .notDetermined: return "未请求"
        case .restricted: return "被限制"
        case .denied: return "已拒绝"
        case .authorizedWhenInUse: return "使用期间"
        case .authorizedAlways: return "始终允许"
        @unknown default: return "未知"
        }
    }

    var needsAlwaysUpgrade: Bool {
        authStatus == .authorizedWhenInUse
    }
}
