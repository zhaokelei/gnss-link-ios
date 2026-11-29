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

    var onLog: ((String) -> Void)?
    /// 配对成功并存好记录后回调，用于通知上层刷新「已就绪」状态
    var onPaired: (() -> Void)?

    private let bridge = WrapPinBridge()
    private let store = PairingRecordStore()
    private var publisher: NetService?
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
                self.phase = .showingPIN(pin)
                self.log("已生成配对码 \(pin)，请到设置里输入")
            },
            onProgress: { [weak self] stage in
                guard let self, self.running else { return }
                self.progressText = stage.text
                self.log(stage.text)
                // 系统连上了但还没出码，说明正处在等待用户去设置的状态
                if case .waitingForSettings = self.phase,
                   stage == .tcpIPv4 || stage == .tcpIPv6 {
                    self.phase = .waitingForSettings
                }
            },
            onFinished: { [weak self] result in
                guard let self else { return }
                self.stopPublishing()
                self.running = false

                switch result {
                case .success(let outcome):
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
        stopPublishing()
        if case .success = phase {
            // 成功的结果保留，不要被取消覆盖
        } else {
            phase = .idle
        }
        log("已取消配对")
    }

    // MARK: - Bonjour 广播

    /// 把 Rust 给的广播信息发布出去。系统靠这个发现我们。
    private func publish(_ advertisement: PairingAdvertisement) {
        stopPublishing()

        let service = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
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
        log("已广播配对服务，等待系统发现")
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
        publisher?.stop()
    }
}

// MARK: - NetServiceDelegate

extension PairingCoordinator: NetServiceDelegate {

    func netServiceDidPublish(_ sender: NetService) {
        guard sender === publisher else { return }
        log("广播已生效，请打开 设置 → 隐私与安全性 → 开发者模式")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard sender === publisher else { return }
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        phase = .failed("广播失败（错误码 \(code)），请确认已连 Wi-Fi")
        log("广播失败，错误码 \(code)")
    }
}
