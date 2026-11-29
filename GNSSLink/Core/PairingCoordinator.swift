import Foundation
import Combine

/// iOS 27+ 的本机配对。
///
/// iOS 18–26 必须先连电脑用 `idevice_pair` 生成 RPPairing 文件再导入；
/// iOS 27 起系统支持六位码，整个流程能在 App 内跑完：
///
///   1. 起一个 Bonjour 服务，广播 `_remotepairing-pairable-host._tcp`
///   2. 系统发现后主动连过来，拿到六位码
///   3. 用户到「设置 → 隐私与安全性 → 开发者模式」输入这个码
///   4. 握手完成，生成配对记录，直接存钥匙串
///
/// 注意：广播必须真的发布出去，系统才会连。只调 Rust 侧不广播会一直卡在
/// 「本机服务已广播」之前那一步。
final class PairingCoordinator: NSObject, ObservableObject {

    enum Phase: Equatable {
        case idle
        case preparing            // 正在起配对引擎
        case waitingForSettings   // 服务已广播，等系统发现
        case showingPIN(String)   // 已生成六位码，等用户输入
        case storing              // 配对成功，正在保存
        case success(device: String)
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "未开始"
            case .preparing: return "正在准备…"
            case .waitingForSettings: return "等待系统发现…"
            case .showingPIN: return "请输入配对码"
            case .storing: return "正在保存…"
            case .success(let device): return "配对成功 · \(device)"
            case .failed(let reason): return reason
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progressText = ""
    /// 超时/异常时的排查提示，界面上单独展示，不混进 phase
    @Published private(set) var hint = ""

    var onLog: ((String) -> Void)?
    /// 配对成功并存好记录后回调，用于通知上层刷新「已就绪」状态
    var onPaired: (() -> Void)?

    /// Bonjour 服务类型。末尾的点不能省，NetService 需要完整 FQDN 形式。
    /// 这个名字必须与 Info.plist 的 NSBonjourServices 逐字一致。
    private static let serviceType = "_remotepairing-pairable-host._tcp."

    private let bridge = WrapPinBridge()
    private let store = PairingRecordStore()
    private var publisher: NetService?
    private var watchdog: Timer?
    private var running = false

    /// 当前设备能不能走六位码流程
    static var supportsOnDevicePairing: Bool {
        if #available(iOS 27.0, *) { return true }
        return false
    }

    // MARK: - 开始配对

    func start() {
        guard !running else { return }
        running = true
        phase = .preparing
        progressText = ""
        hint = ""
        log("开始本机配对")

        bridge.startPairing(
            deviceName: "GNSSLink",
            deviceModel: "iPhone",
            onAdvertisement: { [weak self] advertisement in
                guard let self, self.running else { return }
                self.publish(advertisement)
            },
            onPIN: { [weak self] pin in
                guard let self, self.running else { return }
                self.stopWatchdog()
                self.hint = ""
                self.phase = .showingPIN(pin)
                self.log("已生成配对码 \(pin)，请到设置里输入")
            },
            onProgress: { [weak self] stage in
                guard let self, self.running else { return }
                self.progressText = stage.text
                self.log(stage.text)
                // 系统连上了说明广播是通的，超时告警可以撤掉
                if stage == .tcpIPv4 || stage == .tcpIPv6 || stage == .handshake {
                    self.stopWatchdog()
                    self.hint = ""
                }
            },
            onFinished: { [weak self] result in
                guard let self else { return }
                self.stopWatchdog()
                self.stopPublishing()
                self.running = false

                switch result {
                case .success(let outcome):
                    self.hint = ""
                    self.phase = .storing
                    do {
                        try self.store.save(outcome.record)
                        let name = outcome.deviceName.isEmpty ? "本机" : outcome.deviceName
                        self.phase = .success(device: name)
                        self.log("配对成功，记录已保存到钥匙串")
                        self.onPaired?()
                    } catch {
                        self.phase = .failed(error.localizedDescription)
                        self.log("保存配对记录失败：\(error.localizedDescription)")
                    }

                case .failure(let error):
                    self.hint = ""
                    self.phase = .failed(error.localizedDescription)
                    self.log("配对失败：\(error.localizedDescription)")
                }
            }
        )
    }

    func cancel() {
        guard running else { return }
        running = false
        bridge.cancelPairing()
        stopWatchdog()
        stopPublishing()
        hint = ""
        if case .success = phase {
            // 成功的结果保留，不要被取消覆盖
        } else {
            phase = .idle
        }
        log("已取消配对")
    }

    // MARK: - Bonjour 广播

    /// 把 Rust 给的广播信息发布出去。系统靠这个发现我们。
    ///
    /// 这里有三个必须同时成立的前提，缺一个就会卡在「等待系统」：
    ///   1. Info.plist 里有 NSBonjourServices 声明 `_remotepairing-pairable-host._tcp`
    ///   2. 本地网络权限已授予（首次会弹窗，被拒后静默失败）
    ///   3. 开发者模式已开启
    private func publish(_ advertisement: PairingAdvertisement) {
        stopPublishing()

        let service = NetService(
            domain: "",
            type: Self.serviceType,
            name: advertisement.serviceIdentifier,
            port: advertisement.port
        )
        service.includesPeerToPeer = true
        service.delegate = self
        service.setTXTRecord(NetService.data(fromTXTRecord: advertisement.textRecords))
        service.schedule(in: .main, forMode: .common)
        service.publish()
        publisher = service

        phase = .waitingForSettings
        log("已广播配对服务（\(Self.serviceType)），等待系统发现")

        // 兜底：广播如果静默失败（权限被拒时 NetService 可能不回调），
        // 30 秒还没出码就主动提示，别让用户干等
        startWatchdog()
    }

    /// 30 秒没出码就提示排查方向。出码或结束时自动取消。
    private func startWatchdog() {
        watchdog?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: false) { [weak self] _ in
            guard let self, self.running else { return }
            if case .showingPIN = self.phase { return }
            if case .success = self.phase { return }
            self.hint = "超过 30 秒没拿到配对码。请检查开发者模式是否已开启、Wi-Fi 是否连着、"
                + "以及「设置 → 隐私与安全性 → 本地网络」里本 App 是否被允许。"
            self.log("配对超时：30 秒未收到系统连接")
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    private func stopPublishing() {
        publisher?.stop()
        publisher?.remove(from: .main, forMode: .common)
        publisher?.delegate = nil
        publisher = nil
    }

    private func log(_ text: String) {
        onLog?(text)
    }

    deinit {
        watchdog?.invalidate()
        publisher?.stop()
    }
}

// MARK: - NetServiceDelegate

extension PairingCoordinator: NetServiceDelegate {

    func netServiceDidPublish(_ sender: NetService) {
        guard sender === publisher else { return }
        log("广播已生效，等待系统连接")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard sender === publisher else { return }
        stopWatchdog()
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        // -72008 / -72007 基本都是缺 NSBonjourServices 声明或权限被拒
        let detail: String
        switch code {
        case -72008, -72007:
            detail = "广播被系统拒绝（\(code)）。请到「设置 → 隐私与安全性 → 本地网络」允许本 App，然后重试。"
        default:
            detail = "广播失败（错误码 \(code)）。请确认已连 Wi-Fi 且本地网络权限已允许。"
        }
        phase = .failed(detail)
        log("广播失败，错误码 \(code)")
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard sender === publisher else { return }
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        log("配对服务解析失败，错误码 \(code)")
    }
}
