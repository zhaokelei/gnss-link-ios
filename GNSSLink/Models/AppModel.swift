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

    /// 传输方式：局域网 UDP 或蓝牙 BLE
    @Published var mode: LinkMode {
        didSet {
            defaults.set(mode.rawValue, forKey: Key.mode)
            // 切换链路时如果正在共享，直接换一条通道继续，用户不用手动停再开
            if running, oldValue != mode { restartLink() }
        }
    }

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
    let ble = BleLink()
    private let engine = LocationEngine()
    private let audio = KeepAliveAudio()

    private var refreshTimer: Timer?
    private var lastFixDate: Date?
    private var lastBaseAgeMs: Int64 = 0
    private var lastRateCount = 0
    private var bag = Set<AnyCancellable>()

    private enum Key {
        static let host = "gnsslink.host"
        static let port = "gnsslink.port"
        static let sid = "gnsslink.sid"
        static let localPort = "gnsslink.localPort"
        static let keepAudio = "gnsslink.keepAudio"
        static let mode = "gnsslink.linkMode"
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

        if let saved = defaults.string(forKey: Key.mode),
           let savedMode = LinkMode(rawValue: saved) {
            mode = savedMode
        } else {
            mode = .wifi
        }
        // 允许用环境变量强制指定链路，CI 截图时用得上
        if let forced = environment["GNSSLINK_MODE"],
           let forcedMode = LinkMode(rawValue: forced) {
            mode = forcedMode
        }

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

        ble.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        ble.onOnlineChanged = { [weak self] value in
            DispatchQueue.main.async { self?.online = value }
        }
        ble.onRtt = { [weak self] value in
            DispatchQueue.main.async { self?.rttMs = value }
        }
        ble.onReceive = { [weak self] in
            DispatchQueue.main.async { self?.rxCount += 1 }
        }

        // ble 是独立的 ObservableObject，界面观察的是 AppModel，
        // 这里把它的变化转发过来，否则连接状态、MTU 不会刷新
        ble.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &bag)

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

        let room = sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSid = room.isEmpty ? LinkProtocol.defaultSid : room
        if room.isEmpty { sid = finalSid }

        // 局域网需要先校验地址；蓝牙走自动发现，不要求填 IP
        if mode == .wifi {
            let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty else {
                appendLog("请先填写接收端 IP，或切换到蓝牙模式")
                return
            }
            guard (1...65535).contains(port) else {
                appendLog("端口不合法：\(port)")
                return
            }
        }

        running = true
        online = false
        txCount = 0
        rxCount = 0
        fixCount = 0
        rttMs = -1
        rateHz = 0
        lastRateCount = 0

        guard openLink(sid: finalSid) else {
            running = false
            return
        }

        engine.start()
        if keepAudioOn { audio.start() }

        startRefreshTimer()
        appendLog("开始共享定位 · \(mode.title)")
    }

    /// 按当前链路打开通道。局域网失败要回滚，蓝牙是异步连，启动即视为成功。
    private func openLink(sid: String) -> Bool {
        switch mode {
        case .wifi:
            let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
            return link.start(host: address, port: port, sid: sid, localPort: localPort)
        case .ble:
            ble.start(sid: sid)
            return true
        }
    }

    private func closeLink() {
        link.stop()
        ble.stop()
    }

    /// 运行中切换链路：关掉旧的，开新的，定位不停
    private func restartLink() {
        let room = sid.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalSid = room.isEmpty ? LinkProtocol.defaultSid : room

        closeLink()
        online = false
        rttMs = -1
        appendLog("切换链路 → \(mode.title)")

        if !openLink(sid: finalSid) {
            appendLog("链路切换失败，已停止共享")
            stop()
        }
    }

    func stop() {
        guard running else { return }
        running = false

        // 先停定位，避免停止过程中还有新帧进入发送队列
        engine.stop()
        closeLink()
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

        let sent: Bool
        switch mode {
        case .wifi:
            sent = link.send(frame)
        case .ble:
            sent = ble.send(frame)
        }
        if sent {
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
        return mode == .ble ? "等待蓝牙" : "等待接收端"
    }

    /// 链路目标描述，显示在指标区上方
    var targetText: String {
        switch mode {
        case .wifi:
            let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
            return address.isEmpty ? "未填写接收端" : "\(address):\(port)"
        case .ble:
            if ble.connected { return "\(ble.peerName) · \(ble.mtu) 字节/包" }
            return ble.selectedName.isEmpty ? "未连接蓝牙设备" : ble.selectedName
        }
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
