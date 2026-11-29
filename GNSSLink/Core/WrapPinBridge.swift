import Foundation
import CryptoKit
import WrapPinPairingFFI

/// WrapPinPairingFFI 的 Swift 封装。
///
/// 底层是 Rust 写的 idevice（MIT 许可）桥接层，提供两件事：
///  1. 远程配对：生成 RPPairing 记录，或在 iOS 27+ 上走六位码流程；
///  2. 定位会话：连接 com.apple.dt.simulatelocation，把坐标写进系统。
///
/// 定位会话是「长连接 + 持续写」的模型，不是一次调用就结束：
/// 开一次会话后可以反复调 `update()` 改坐标，直到 `cancel()`。
/// 这一点和我们的 LOC 帧流天然契合——每收到一帧就更新一次。
final class WrapPinBridge {

    // MARK: - 定位会话

    /// 定位会话失败时的阶段，与 C 头文件里的 WPLocationStage 一一对应
    enum Stage: Int32 {
        case unknown = 0
        case pairingRecord = 1
        case discovery = 2
        case vpnConnection = 3
        case pairVerification = 4
        case tunnelCreation = 5
        case tunnelConnection = 6
        case tunnelSecurity = 7
        case serviceDirectory = 8
        case serviceHandshake = 9
        case locationService = 10
        case locationInitialWrite = 11
        case locationActiveWrite = 12
        case locationEngine = 13
        case locationRestore = 14
        case cancelled = 15

        var text: String {
            switch self {
            case .unknown: return "未知错误"
            case .pairingRecord: return "配对记录无效"
            case .discovery: return "找不到本机配对服务"
            case .vpnConnection: return "隧道未连接"
            case .pairVerification: return "设备身份校验失败"
            case .tunnelCreation: return "隧道创建失败"
            case .tunnelConnection: return "隧道连接失败"
            case .tunnelSecurity: return "隧道加密失败"
            case .serviceDirectory: return "服务目录不可用"
            case .serviceHandshake: return "服务握手超时"
            case .locationService: return "定位服务不可用"
            case .locationInitialWrite: return "首次写入坐标失败"
            case .locationActiveWrite: return "更新坐标失败"
            case .locationEngine: return "定位引擎异常"
            case .locationRestore: return "恢复真实位置失败"
            case .cancelled: return "已取消"
            }
        }
    }

    enum BridgeError: LocalizedError {
        case invalidRecord(String)
        case sessionFailed(String, Stage, recoverable: Bool)
        case unknown

        var errorDescription: String? {
            switch self {
            case .invalidRecord(let reason):
                return "配对记录无效：\(reason)"
            case .sessionFailed(let message, let stage, let recoverable):
                let suffix = recoverable ? "（可重试）" : ""
                return "\(stage.text)：\(message)\(suffix)"
            case .unknown:
                return "未知错误"
            }
        }
    }

    private var session: OpaquePointer?
    private var sessionQueue = DispatchQueue(label: "gnsslink.wrappin.session")
    private var started = false

    // MARK: - 配对记录校验

    /// 校验一份 RPPairing 文件内容。失败时抛出具体原因，便于界面提示。
    ///
    /// 校验项来自 WrapPin 的实现：
    ///  - 必须是 plist；
    ///  - 必须有 32 字节的 public_key / private_key，且两者配对（Curve25519）；
    ///  - 必须有 16 字节的 alt_irk，服务发现要用；
    ///  - 不能是 Lockdown 记录（那种给 SideStore 用的，不能用于远程配对）。
    static func validatePairingRecord(_ data: Data) throws -> PairingSummary {
        let propertyList: Any
        do {
            propertyList = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw BridgeError.invalidRecord("不是有效的 plist 文件")
        }

        guard let dictionary = propertyList as? [String: Any] else {
            throw BridgeError.invalidRecord("文件结构不对")
        }

        // Lockdown 记录的特征：有 HostID / HostCertificate，但没有密钥对
        if dictionary["public_key"] == nil, dictionary["private_key"] == nil,
           dictionary["HostID"] != nil || dictionary["HostCertificate"] != nil {
            throw BridgeError.invalidRecord("这是 Lockdown 配对文件，请改用 Remote pairing")
        }

        guard let publicKey = dictionary["public_key"] as? Data, publicKey.count == 32 else {
            throw BridgeError.invalidRecord("缺少 32 字节 public_key")
        }
        guard let privateKey = dictionary["private_key"] as? Data, privateKey.count == 32 else {
            throw BridgeError.invalidRecord("缺少 32 字节 private_key")
        }
        guard let identifier = dictionary["identifier"] as? String,
              !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BridgeError.invalidRecord("缺少设备标识")
        }
        guard let altIRK = dictionary["alt_irk"] as? Data, altIRK.count == 16 else {
            throw BridgeError.invalidRecord("缺少 16 字节 alt_irk")
        }

        // 用 CryptoKit 验证密钥对真的配套，防止导入错文件
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
            guard key.publicKey.rawRepresentation == publicKey else {
                throw BridgeError.invalidRecord("公钥与私钥不匹配")
            }
        } catch let error as BridgeError {
            throw error
        } catch {
            throw BridgeError.invalidRecord("密钥格式错误")
        }

        let digest = SHA256.hash(data: publicKey)
        let fingerprint = digest.prefix(6).map { String(format: "%02X", $0) }
            .joined(separator: ":")

        return PairingSummary(
            identifier: identifier,
            fingerprint: fingerprint,
            altIRK: altIRK
        )
    }

    // MARK: - 六位码配对（iOS 27+）

    /// 配对进度阶段，对应 C 头文件里的 stage 注释
    enum PairingStage: Int32 {
        case listenerReady = 1
        case tcpIPv4 = 2
        case tcpIPv6 = 3
        case handshake = 4
        case oldPairVerify = 5
        case rejected = 6

        var text: String {
            switch self {
            case .listenerReady: return "本机服务已广播"
            case .tcpIPv4: return "系统已连接（IPv4）"
            case .tcpIPv6: return "系统已连接（IPv6）"
            case .handshake: return "正在握手"
            case .oldPairVerify: return "系统走了旧的校验方式"
            case .rejected: return "系统拒绝了本次配对"
            }
        }
    }

    /// 配对成功后的设备信息
    struct PairingOutcome {
        let deviceName: String
        let deviceModel: String
        let deviceUDID: String
        /// 生成的 RPPairing 记录，直接存钥匙串
        let record: Data
        let altIRK: Data
    }

    /// 六位码配对会话。
    ///
    /// 流程（iOS 27+ 支持，18–26 必须用电脑生成文件）：
    ///   1. 本机起一个 Bonjour 服务，广播 `_remotepairing-pairable-host._tcp`
    ///   2. 系统发现后主动连过来，App 拿到一个六位码
    ///   3. 用户到「设置 → 隐私与安全性 → 开发者模式」里输入这个码
    ///   4. 握手完成，生成配对记录
    ///
    /// 全程不需要电脑，也不需要外部工具。
    private var pairingSession: OpaquePointer?

    /// 开始配对。回调都在主线程。
    func startPairing(
        deviceName: String = "GNSSLink",
        deviceModel: String = "iPhone",
        onAdvertisement: @escaping (PairingAdvertisement) -> Void,
        onPIN: @escaping (String) -> Void,
        onProgress: @escaping (PairingStage) -> Void,
        onFinished: @escaping (Result<PairingOutcome, Error>) -> Void
    ) {
        cancelPairing()

        guard let session = wp_remote_pairing_session_create() else {
            onFinished(.failure(BridgeError.unknown))
            return
        }
        pairingSession = session

        let box = PairingCallbackBox(
            onAdvertisement: onAdvertisement,
            onPIN: onPIN,
            onProgress: onProgress,
            onFinished: onFinished
        )
        let context = Unmanaged.passRetained(box).toOpaque()
        let sessionBits = UInt(bitPattern: session)

        DispatchQueue.global(qos: .userInitiated).async {
            var result = WPRemotePairingResult()
            let code = deviceName.withCString { hostName in
                deviceModel.withCString { hostModel in
                    wp_remote_pairing_session_run(
                        session,
                        hostName,
                        hostModel,
                        gnsslinkPairingReadyCallback,
                        gnsslinkPairingPINCallback,
                        gnsslinkPairingProgressCallback,
                        context,
                        &result
                    )
                }
            }

            // 把 C 结果拷成 Swift 值，再销毁
            let message = result.error_message.map { String(cString: $0) } ?? ""
            let name = result.device_name.map { String(cString: $0) } ?? ""
            let model = result.device_model.map { String(cString: $0) } ?? ""
            let udid = result.device_udid.map { String(cString: $0) } ?? ""
            let record = result.pairing_record.map {
                Data(bytes: $0, count: result.pairing_record_length)
            }
            let irk = result.host_alt_irk.map {
                Data(bytes: $0, count: result.host_alt_irk_length)
            }
            wp_remote_pairing_result_destroy(&result)

            DispatchQueue.main.async {
                if let session = OpaquePointer(bitPattern: sessionBits) {
                    wp_remote_pairing_session_destroy(session)
                }
                let box = Unmanaged<PairingCallbackBox>.fromOpaque(context).takeRetainedValue()

                if code == 0, let record, !record.isEmpty {
                    box.onFinished(.success(PairingOutcome(
                        deviceName: name,
                        deviceModel: model,
                        deviceUDID: udid,
                        record: record,
                        altIRK: irk ?? Data()
                    )))
                } else {
                    let reason = message.isEmpty ? "配对未完成（错误码 \(code)）" : message
                    box.onFinished(.failure(BridgeError.invalidRecord(reason)))
                }
            }
        }
    }

    func cancelPairing() {
        guard let session = pairingSession else { return }
        pairingSession = nil
        wp_remote_pairing_session_cancel(session)
    }

    // MARK: - 定位会话

    /// 启动定位注入会话。
    ///
    /// - Parameters:
    ///   - record: RPPairing 文件的原始字节
    ///   - peerAddress: 本机隧道对端地址，LocalDevVPN 固定是 10.7.0.1
    ///   - port: 远程配对服务端口，由服务发现得到
    ///   - serviceIdentifier: Bonjour 服务名，由服务发现得到
    ///   - authTag: 设备身份校验标签，由服务发现得到
    ///   - latitude / longitude: 初始坐标
    ///   - onStarted: 首次坐标写入成功的回调，之后可以开始 update
    func startSession(
        record: Data,
        peerAddress: String = "10.7.0.1",
        port: UInt16,
        serviceIdentifier: String,
        authTag: String,
        latitude: Double,
        longitude: Double,
        onStarted: @escaping () -> Void,
        onFinished: @escaping (Result<Void, Error>) -> Void
    ) {
        cancel()

        guard let session = wp_location_session_create() else {
            onFinished(.failure(BridgeError.unknown))
            return
        }
        self.session = session
        started = false

        // 会话是阻塞调用，必须放在后台线程，否则会卡死主界面
        sessionQueue.async { [weak self] in
            var result = WPLocationResult()

            let context = Unmanaged.passRetained(
                CallbackBox(onStarted: onStarted)
            ).toOpaque()

            let status = record.withUnsafeBytes { buffer -> Int32 in
                guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 2
                }
                return wp_location_session_run(
                    session,
                    base,
                    buffer.count,
                    peerAddress,
                    port,
                    serviceIdentifier,
                    authTag,
                    latitude,
                    longitude,
                    { ctx in
                        guard let ctx else { return }
                        let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                        box.onStarted()
                    },
                    context,
                    &result
                )
            }

            Unmanaged<CallbackBox>.fromOpaque(context).release()

            let errorMessage = result.error_message.map { String(cString: $0) } ?? ""
            let stage = Stage(rawValue: result.error_stage) ?? .unknown
            let recoverable = result.error_is_recoverable != 0
            wp_location_result_destroy(&result)

            self?.started = false

            if status == 0 {
                onFinished(.success(()))
            } else {
                onFinished(.failure(
                    BridgeError.sessionFailed(
                        errorMessage.isEmpty ? "会话中断" : errorMessage,
                        stage,
                        recoverable: recoverable
                    )
                ))
            }
        }
    }

    /// 会话运行中更新坐标。返回 false 表示会话还没就绪或已结束。
    ///
    /// 内部只更新一个共享变量，真正的写设备发生在 Rust 侧每 200ms 的轮询里，
    /// 所以这里可以高频调用而不会阻塞。
    @discardableResult
    func update(latitude: Double, longitude: Double) -> Bool {
        guard let session, started else { return false }
        return wp_location_session_update(session, latitude, longitude) == 0
    }

    /// 停止会话。Rust 侧会向设备发送 clear 指令，把定位恢复成真实位置。
    func cancel() {
        guard let session else { return }
        self.session = nil
        started = false
        wp_location_session_cancel(session)
        // session 对象本身由 Rust 侧在线程退出后销毁，这里不能 destroy，
        // 否则会和正在跑的 run() 抢指针
    }

    deinit {
        if let session {
            wp_location_session_cancel(session)
        }
    }
}

/// 配对记录摘要，给界面显示用
struct PairingSummary {
    let identifier: String
    let fingerprint: String
    let altIRK: Data
}

/// 回调上下文。C 侧只传 void*，这里把 Swift 闭包挂上去。
private final class CallbackBox {
    let onStarted: () -> Void

    init(onStarted: @escaping () -> Void) {
        self.onStarted = onStarted
    }
}

// MARK: - 六位码配对的广播信息与回调

/// Rust 侧要求 App 广播的 Bonjour 记录
struct PairingAdvertisement {
    let serviceIdentifier: String
    let port: Int32
    let textRecords: [String: Data]
}

/// 配对回调的承载对象。C 侧只给 void*，把 Swift 闭包挂在这上面。
private final class PairingCallbackBox {
    let onAdvertisement: (PairingAdvertisement) -> Void
    let onPIN: (String) -> Void
    let onProgress: (WrapPinBridge.PairingStage) -> Void
    let onFinished: (Result<WrapPinBridge.PairingOutcome, Error>) -> Void

    init(onAdvertisement: @escaping (PairingAdvertisement) -> Void,
         onPIN: @escaping (String) -> Void,
         onProgress: @escaping (WrapPinBridge.PairingStage) -> Void,
         onFinished: @escaping (Result<WrapPinBridge.PairingOutcome, Error>) -> Void) {
        self.onAdvertisement = onAdvertisement
        self.onPIN = onPIN
        self.onProgress = onProgress
        self.onFinished = onFinished
    }
}

/// 广播信息就绪：App 必须立刻把它发布到 Bonjour，否则系统发现不了
private let gnsslinkPairingReadyCallback: WPRemotePairingReadyCallback = {
    context, serviceIdentifier, port, keys, values, count in
    guard let context, let serviceIdentifier, let keys, let values else { return }

    var records: [String: Data] = [:]
    for index in 0..<Int(count) {
        guard let key = keys[index], let value = values[index] else { continue }
        records[String(cString: key)] = Data(String(cString: value).utf8)
    }

    let advertisement = PairingAdvertisement(
        serviceIdentifier: String(cString: serviceIdentifier),
        port: Int32(port),
        textRecords: records
    )
    let box = Unmanaged<PairingCallbackBox>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async { box.onAdvertisement(advertisement) }
}

/// 六位码生成：展示给用户，让他去开发者模式里输入
private let gnsslinkPairingPINCallback: WPRemotePairingPINCallback = { context, pin in
    guard let context, let pin else { return }
    let value = String(cString: pin)
    let box = Unmanaged<PairingCallbackBox>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async { box.onPIN(value) }
}

/// 连接进度，仅用于界面提示
private let gnsslinkPairingProgressCallback: WPRemotePairingProgressCallback = { context, stage in
    guard let context else { return }
    let value = WrapPinBridge.PairingStage(rawValue: stage) ?? .listenerReady
    let box = Unmanaged<PairingCallbackBox>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async { box.onProgress(value) }
}
