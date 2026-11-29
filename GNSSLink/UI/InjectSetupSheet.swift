import SwiftUI
import UniformTypeIdentifiers

/// 定位注入配置面板。
///
/// 这里把三个前置条件一次讲清楚，避免用户在失败后到处猜：
///   1. 开发者模式
///   2. 本机通道（App 内置隧道）
///   3. RPPairing 配对文件
struct InjectSetupSheet: View {

    @ObservedObject var injector: LocationInjector
    /// 隧道状态单独观察，否则它变了界面不刷新
    @ObservedObject var tunnel: DeviceTunnel
    /// 六位码配对状态
    @ObservedObject var pairing: PairingCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var importing = false
    @State private var message = ""
    @State private var messageIsError = false
    @State private var summary: PairingSummary?

    var body: some View {
        ZStack {
            BackgroundGlow()

            ScrollView {
                VStack(spacing: 14) {
                    header
                    checklistCard
                    recordCard
                    onDevicePairingCard
                    if !message.isEmpty { messageCard }
                    tunnelCard
                    Color.clear.frame(height: 8)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
        }
        .preferredColorScheme(.dark)
        .task {
            // 打开面板时同步一次隧道真实状态（可能用户在系统设置里动过）
            await tunnel.refresh()
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.propertyList, .xml, .data],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("定位注入")
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text("把收到的坐标写进系统定位")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 三个前置条件

    private var checklistCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("三个条件缺一不可")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))

                stepRow(
                    index: 1,
                    title: "开启开发者模式",
                    detail: "设置 → 隐私与安全性 → 开发者模式，开启后重启设备",
                    done: nil
                )
                stepRow(
                    index: 2,
                    title: "本机通道已连接",
                    detail: "App 内置隧道，在本页下方开启",
                    done: tunnel.isConnected
                )
                stepRow(
                    index: 3,
                    title: "完成设备配对",
                    detail: injector.hasRecord
                        ? "已就绪"
                        : (PairingCoordinator.supportsOnDevicePairing
                            ? "用下方「开始本机配对」拿六位码，不需要电脑"
                            : "iOS 26 及以下需要用电脑生成 RPPairing 文件后导入"),
                    done: injector.hasRecord
                )
            }
            .padding(18)
        }
    }

    private func stepRow(index: Int, title: String, detail: String, done: Bool?) -> some View {
        HStack(alignment: .top, spacing: 11) {
            ZStack {
                Circle()
                    .fill(done == true ? Theme.ok.opacity(0.2) : Color.white.opacity(0.08))
                    .frame(width: 22, height: 22)
                if done == true {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.ok)
                } else {
                    Text("\(index)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 配对文件

    private var recordCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("配对文件")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    if injector.hasRecord {
                        Text("已就绪")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.ok)
                    } else {
                        Text("未导入")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.warn)
                    }
                }

                if let summary {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(summary.identifier)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(summary.fingerprint)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.4))
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        importing = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.badge.plus")
                                .font(.system(size: 12, weight: .semibold))
                            Text(injector.hasRecord ? "重新导入" : "导入配对文件")
                                .font(.system(size: 13, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                    }
                    .buttonStyle(.plain)
                    .glassEffectContainerCompat(cornerRadius: 21)

                    if injector.hasRecord {
                        Button {
                            injector.removeRecord()
                            summary = nil
                            show("配对文件已删除", error: false)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.bad.opacity(0.9))
                                .frame(width: 42, height: 42)
                                .background(Color.white.opacity(0.06), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text("文件里是设备私钥，只存在本机钥匙串，不会上传。")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.32))

                // 没文件的时候把「怎么弄到这个文件」讲清楚，
                // 否则用户只看到一个导入按钮，根本不知道去哪找文件
                if !injector.hasRecord {
                    Divider()
                        .overlay(Color.white.opacity(0.08))
                        .padding(.vertical, 2)

                    if PairingCoordinator.supportsOnDevicePairing {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("iOS 27 及以上：不用这个文件")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Theme.ok.opacity(0.9))
                            Text("直接用上面「本机配对」拿六位码即可，配对成功后文件会自动生成，"
                                 + "不需要电脑，也不需要手动导入。")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.42))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("这个文件怎么来（iOS 26 及以下）")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.75))
                            Text("必须用一台电脑生成，手机上没有别的办法。步骤：")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.42))
                            Text("1. 电脑装 libimobiledevice（macOS: brew install libimobiledevice；"
                                 + "Windows: 下载 libimobiledevice 发行包）")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.42))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("2. iPhone 用数据线连上电脑，手机上点「信任此电脑」")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.42))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("3. 电脑终端执行：idevice_pair --udid <你的设备UDID> --name GNSSLink")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Theme.accent.opacity(0.85))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("4. 生成一个 .plist 配对文件，用 AirDrop 或微信传到手机")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.42))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("5. 回到本页点「导入配对文件」，选中它")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.42))
                                .fixedSize(horizontal: false, vertical: true)
                            Text("设备 UDID 在「设置 → 通用 → 关于本机」里长按可复制。")
                                .font(.system(size: 9))
                                .foregroundStyle(.white.opacity(0.28))
                                .padding(.top, 1)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(18)
        }
    }

    // MARK: - iOS 27 六位码配对

    /// iOS 27 起可以完全在手机上完成配对，不需要电脑
    @ViewBuilder
    private var onDevicePairingCard: some View {
        if PairingCoordinator.supportsOnDevicePairing {
            GlassCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("本机配对")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        Text(pairingStatusText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(pairingStatusColor)
                    }

                    // 没开始之前只讲清流程，不堆无关文字
                    if case .idle = pairing.phase {
                        pairingIntro
                    }

                    // 六位码：拿到之前给「去哪等」，拿到之后给「去哪填」
                    switch pairing.phase {
                    case .preparing, .waitingForSettings:
                        pairingWaitingHint
                    case .showingPIN(let pin):
                        pairingPINBlock(pin)
                    case .success(let device):
                        pairingSuccessBlock(device)
                    case .failed(let reason):
                        pairingFailureBlock(reason)
                    default:
                        EmptyView()
                    }

                    Button {
                        toggleOnDevicePairing()
                    } label: {
                        HStack(spacing: 6) {
                            if isPairingBusy {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                            Text(isPairingBusy ? "取消配对" : (pairingFinished ? "重新配对" : "开始本机配对"))
                                .font(.system(size: 13, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                    }
                    .buttonStyle(.plain)
                    .glassEffectContainerCompat(cornerRadius: 21)

                    if !pairingFinished {
                        Text("配对全程需要开着 Wi-Fi、开发者模式保持开启。中途不要切到设置以外的页面。")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.32))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(18)
            }
        }
    }

    /// 开始前的流程说明：把「几步、去哪、填什么」一次说透
    private var pairingIntro: some View {
        VStack(alignment: .leading, spacing: 8) {
            pairingStep(1, "点下方「开始本机配对」",
                        "App 会广播一个配对服务，等系统来连。")
            pairingStep(2, "看这一页出现的六位码",
                        "码出来后本卡片会放大显示，不用去别处找。")
            pairingStep(3, "打开 设置 → 隐私与安全性 → 开发者模式",
                        "页面里会出现「配对开发设备」的输入框。")
            pairingStep(4, "把六位码填进去，点配对",
                        "回来后这里会变成「已完成」，配对文件自动存好。")
        }
    }

    private func pairingStep(_ index: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
                .frame(width: 14, height: 14)
                .background(Theme.accent.opacity(0.16), in: Circle())
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    /// 等待阶段：明确告诉用户「现在该去设置里等着」
    private var pairingWaitingHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.small)
                    .tint(Theme.accent)
                Text("正在等系统来取配对码…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.accent)
            }
            Text("这一步是正常的，通常几秒到十几秒。如果超过 1 分钟没有出现六位码，"
                 + "请检查：① 开发者模式是否已开启并重启过；② Wi-Fi 是否连着；"
                 + "③ 是否点过「允许」本地网络权限。")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.42))
                .fixedSize(horizontal: false, vertical: true)

            if !pairing.progressText.isEmpty {
                Text("当前进度：\(pairing.progressText)")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.32))
            }

            // 超时排查提示
            if !pairing.hint.isEmpty {
                Text(pairing.hint)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func pairingPINBlock(_ pin: String) -> some View {
        VStack(spacing: 8) {
            Text(pin)
                .font(.system(size: 34, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.accent)
                .tracking(6)
            Text("现在去填：设置 → 隐私与安全性 → 开发者模式 → 配对开发设备")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("输入这 6 位数字后点「配对」。本页不用关，回来就会自动变「已完成」。")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.35))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(Theme.accent.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func pairingSuccessBlock(_ device: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 14))
                .foregroundStyle(Theme.ok)
            VStack(alignment: .leading, spacing: 2) {
                Text("配对完成 · \(device)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.ok)
                Text("配对文件已自动保存，不用再手动导入。下一步去上面开「本机通道」。")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.42))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func pairingFailureBlock(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.bad)
            VStack(alignment: .leading, spacing: 3) {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.bad)
                    .fixedSize(horizontal: false, vertical: true)
                Text("常见原因：开发者模式没开、Wi-Fi 断了、或本地网络权限被拒。改好后点「重新配对」。")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private var isPairingBusy: Bool {
        switch pairing.phase {
        case .idle, .success, .failed: return false
        default: return true
        }
    }

    private var pairingFinished: Bool {
        if case .success = pairing.phase { return true }
        return false
    }

    private var pairingStatusText: String {
        switch pairing.phase {
        case .idle: return "未开始"
        case .preparing: return "准备中"
        case .waitingForSettings: return "等待系统"
        case .showingPIN: return "待输入"
        case .storing: return "保存中"
        case .success: return "已完成"
        case .failed: return "失败"
        }
    }

    private var pairingStatusColor: Color {
        switch pairing.phase {
        case .success: return Theme.ok
        case .failed: return Theme.bad
        case .idle: return .white.opacity(0.4)
        default: return Theme.warn
        }
    }

    private func toggleOnDevicePairing() {
        if isPairingBusy {
            pairing.cancel()
        } else {
            pairing.start()
        }
    }

    // MARK: - 消息

    private var messageCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: messageIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(messageIsError ? Theme.warn : Theme.ok)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color.white.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 内置隧道

    private var tunnelCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("本机通道")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Text(tunnelStatusText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(tunnelStatusColor)
                }

                Text("App 自带隧道，不需要装 LocalDevVPN 之类的外部工具。它只把发往 10.7.0.1 的连接反射回本机，让系统认可定位注入请求；不代理上网，公网 IP 不变。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)

                if let error = tunnel.lastError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    toggleTunnel()
                } label: {
                    HStack(spacing: 6) {
                        if tunnel.isStarting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        }
                        Text(tunnelButtonText)
                            .font(.system(size: 12, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(tunnel.isStarting)

                Text("注意：隧道依赖签名时的 Packet Tunnel 权限。如果这个按钮一直报错，说明当前签名没有该权限，需要重新用带权限的证书签名。")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.32))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
        }
    }

    private var tunnelStatusText: String {
        if tunnel.isStarting { return "连接中" }
        switch tunnel.status {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .disconnecting: return "断开中"
        case .invalid: return "未配置"
        default: return "未连接"
        }
    }

    private var tunnelStatusColor: Color {
        if tunnel.isStarting { return Theme.warn }
        switch tunnel.status {
        case .connected: return Theme.ok
        case .invalid: return .white.opacity(0.4)
        default: return Theme.warn
        }
    }

    private var tunnelButtonText: String {
        tunnel.isConnected ? "断开隧道" : "启动隧道"
    }

    private func toggleTunnel() {
        Task {
            if tunnel.isConnected {
                tunnel.stop()
            } else {
                let ok = await tunnel.start()
                if !ok, let error = tunnel.lastError {
                    show(error, error: true)
                }
            }
        }
    }

    // MARK: - 导入

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let parsed = try injector.importRecord(from: url)
                summary = parsed
                show("配对文件已导入 · \(parsed.fingerprint)", error: false)
            } catch {
                show(error.localizedDescription, error: true)
            }
        case .failure(let error):
            show("选择文件失败：\(error.localizedDescription)", error: true)
        }
    }

    private func show(_ text: String, error: Bool) {
        message = text
        messageIsError = error
    }
}
