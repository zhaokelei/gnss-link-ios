import SwiftUI
import UIKit

struct RootView: View {

    @ObservedObject var model: AppModel
    @StateObject private var scanner = ReceiverScanner()
    @State private var logsExpanded = false
    @State private var showScan = false
    @State private var showBle = false
    @State private var showInject = false
    @Namespace private var glassNamespace

    var body: some View {
        ZStack {
            BackgroundGlow()

            ScrollView {
                VStack(spacing: 14) {
                    header
                    AuthorFooter()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, -8)
                        .padding(.bottom, 2)
                    rolePicker
                    coordinateCard
                    metricsGrid
                    configCard
                    if model.role == .sender {
                        keepAliveCard
                    } else {
                        injectCard
                    }
                    logCard
                    // 给底部悬浮按钮留出空间，否则最后一张卡片会被盖住
                    Color.clear.frame(height: 76)
                }
                .padding(.horizontal, 18)
                .padding(.top, 6)
            }
            .scrollIndicators(.hidden)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                // 接收端还没导入配对文件时，把提示放在按钮上方，
                // 避免被按钮和它的渐变底衬压住
                if model.role == .receiver, !model.injector.hasRecord {
                    Button {
                        showInject = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                            // iOS 27 走六位码，不该再让用户以为要去弄文件
                            Text(PairingCoordinator.supportsOnDevicePairing
                                 ? "还需要完成本机配对才能注入定位"
                                 : "需要先导入配对文件才能注入系统定位")
                                .font(.system(size: 11))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(Theme.warn)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Theme.warn.opacity(0.12),
                                    in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                actionButton
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            .background(
                LinearGradient(
                    colors: [Color.black.opacity(0), Color.black.opacity(0.6)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            )
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .onAppear {
            scanner.onLog = { [weak model] text in model?.note(text) }
            #if DEBUG
            // 仅用于自动化截图：带 -autostart 启动参数时直接进入运行态
            if ProcessInfo.processInfo.arguments.contains("-autostart"), !model.running {
                model.start()
            }
            #endif
        }
        .sheet(isPresented: $showScan) {
            ScanSheet(scanner: scanner, port: model.port, sid: model.sid) { ip in
                model.host = ip
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(.thinMaterial)
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showBle) {
            BleSheet(ble: model.ble)
                .presentationDetents([.medium, .large])
                .presentationBackground(.thinMaterial)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showInject) {
            InjectSetupSheet(
                injector: model.injector,
                tunnel: model.injector.tunnel,
                pairing: model.injector.pairing
            )
                .presentationDetents([.large])
                .presentationBackground(.thinMaterial)
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - 顶栏

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("GNSS Link")
                    .font(.system(size: 25, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text("iPhone 定位 · 共享给车机")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
            }

            Spacer(minLength: 8)

            GlassPill {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(model.statusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 8)
    }

    private var statusColor: Color {
        if !model.running { return .white.opacity(0.35) }
        return model.online ? Theme.ok : Theme.warn
    }

    // MARK: - 角色切换

    private var rolePicker: some View {
        HStack(spacing: 6) {
            ForEach(AppRole.allCases) { item in
                let selected = model.role == item
                Button {
                    guard !model.running else { return }
                    withAnimation(.smooth(duration: 0.22)) {
                        model.role = item
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 11, weight: .semibold))
                        Text(item.title)
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(selected ? .white : .white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(
                        Capsule().fill(selected
                                       ? Theme.accent.opacity(0.85)
                                       : Color.white.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.running)
                .opacity(model.running && !selected ? 0.4 : 1)
            }
        }
    }

    // MARK: - 定位注入卡片（接收端专用）

    private var injectCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    showInject = true
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("定位注入")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.92))
                            Text(model.injector.phase.text)
                                .font(.system(size: 11))
                                .foregroundStyle(injectColor)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if model.injector.hasRecord, model.injector.injectedCount > 0 {
                    HStack(spacing: 18) {
                        inlineStat("已注入", "\(model.injector.injectedCount)")
                        inlineStat("纬度", String(format: "%.6f", model.injector.lastLatitude))
                        inlineStat("经度", String(format: "%.6f", model.injector.lastLongitude))
                    }
                }
            }
            .padding(18)
        }
    }

    private var injectColor: Color {
        switch model.injector.phase {
        case .injecting: return Theme.ok
        case .failed: return Theme.bad
        case .idle: return .white.opacity(0.45)
        default: return Theme.warn
        }
    }

    // MARK: - 坐标

    private var coordinateCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("当前位置")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                    Spacer()
                    // 接收端不采集本机定位，不显示定位权限，改显示链路是否在线
                    if model.role == .sender {
                        Text("\(model.fixCount) 帧 · \(model.authText)权限")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.4))
                    } else {
                        Text(model.online ? "接收中 · \(model.rxCount) 帧" : "等待发送端")
                            .font(.system(size: 11))
                            .foregroundStyle(model.online ? Theme.ok : .white.opacity(0.4))
                    }
                }

                Text(model.coordinateText)
                    .font(.system(size: 21, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.55)
                    .lineLimit(1)
                    .contentTransition(.numericText())

                HStack(spacing: 22) {
                    inlineStat("水平精度", String(format: "%.0f m", model.accuracy))
                    inlineStat("海拔", String(format: "%.0f m", model.altitude))
                    inlineStat("速度", String(format: "%.1f km/h", model.speed * 3.6))
                }
            }
            .padding(18)
        }
    }

    private func inlineStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
            Text(value)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.92))
        }
    }

    // MARK: - 指标网格

    private var metricsGrid: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: model.mode.symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.accent.opacity(0.8))
                Text(model.targetText)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 4)

            glassGroup(spacing: 10) {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10),
                              GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    // 接收端显示收到多少帧，发送端显示发出多少帧
                    metric(model.role == .sender ? "发送帧数" : "接收帧数",
                           "\(model.role == .sender ? model.txCount : model.rxCount)",
                           "帧", Theme.accent)
                    metric("往返延迟", model.rttMs >= 0 ? "\(model.rttMs)" : "--", "ms", Theme.ok)
                    metric("源点年龄", model.fixAgeMs >= 0 ? "\(model.fixAgeMs)" : "--", "ms", Theme.warn)
                    metric("刷新率", "\(model.rateHz)", "Hz", Theme.accent)
                }
            }
        }
    }

    private func metric(_ title: String, _ value: String, _ unit: String, _ tint: Color) -> some View {
        GlassCard(cornerRadius: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(value)
                        .font(.system(size: 22, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(tint)
                        .contentTransition(.numericText())
                    Text(unit)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private func glassGroup<C: View>(spacing: CGFloat,
                                     @ViewBuilder content: () -> C) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }

    // MARK: - 网络配置

    private var configCard: some View {
        GlassCard {
            VStack(spacing: 0) {
                linkModePicker
                    .padding(.vertical, 10)
                separator

                if model.role == .receiver {
                    receiverConfigRows
                } else {
                    senderConfigRows
                }

                separator
                configRow("房间码") {
                    TextField("8888", text: $model.sid)
                        .keyboardType(.numbersAndPunctuation)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 16, design: .rounded))
                        .monospacedDigit()
                        .disabled(model.running)
                        .opacity(model.running ? 0.45 : 1)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
        }
    }

    /// 发送端：填目标地址
    @ViewBuilder
    private var senderConfigRows: some View {
        if model.mode == .wifi {
            HStack(spacing: 10) {
                Text("接收端 IP")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.7))
                Spacer(minLength: 6)
                TextField("192.168.1.8", text: $model.host)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .font(.system(size: 16, design: .rounded))
                    .monospacedDigit()
                    .disabled(model.running)
                    .opacity(model.running ? 0.45 : 1)
                    .frame(maxWidth: 130)
                Button {
                    showScan = true
                } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(model.running)
                .opacity(model.running ? 0.4 : 1)
            }
            .frame(height: 46)
            separator
            configRow("接收端口") {
                IntField(placeholder: "7007", value: $model.port)
                    .disabled(model.running)
                    .opacity(model.running ? 0.45 : 1)
            }
            separator
            configRow("本机端口") {
                IntField(placeholder: "7008", value: $model.localPort)
                    .disabled(model.running)
                    .opacity(model.running ? 0.45 : 1)
            }
        } else {
            Button {
                showBle = true
            } label: {
                HStack(spacing: 10) {
                    Text("蓝牙接收端")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer(minLength: 6)
                    Text(model.targetText)
                        .font(.system(size: 13))
                        .foregroundStyle(model.ble.connected
                                         ? Theme.ok : .white.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.3))
                }
                .frame(height: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.running)
            .opacity(model.running ? 0.55 : 1)
        }
    }

    /// 接收端：只需要监听端口，不需要目标地址
    @ViewBuilder
    private var receiverConfigRows: some View {
        if model.mode == .wifi {
            configRow("监听端口") {
                IntField(placeholder: "7007", value: $model.port)
                    .disabled(model.running)
                    .opacity(model.running ? 0.45 : 1)
            }
            separator
            HStack(spacing: 8) {
                Circle()
                    .fill(model.online ? Theme.ok : Color.white.opacity(0.25))
                    .frame(width: 6, height: 6)
                Text(model.online
                     ? "发送端已连接 · \(model.lastRemoteSid.isEmpty ? "—" : "房间码 \(model.lastRemoteSid)")"
                     : "等待发送端广播")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
            }
            .frame(height: 40)
        } else {
            HStack(spacing: 10) {
                Text("蓝牙广播")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.7))
                Spacer(minLength: 6)
                Text(model.receiver.bleAdvertising ? "已开启" : "未开启")
                    .font(.system(size: 13))
                    .foregroundStyle(model.receiver.bleAdvertising
                                     ? Theme.ok : .white.opacity(0.4))
            }
            .frame(height: 46)
            separator
            HStack(spacing: 8) {
                Circle()
                    .fill(model.online ? Theme.ok : Color.white.opacity(0.25))
                    .frame(width: 6, height: 6)
                Text(model.online ? "发送端已连接" : "等待发送端连接")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                Spacer()
            }
            .frame(height: 40)
        }
    }

    /// 链路切换：两个等宽胶囊，选中项填充强调色
    private var linkModePicker: some View {
        HStack(spacing: 6) {
            ForEach(LinkMode.allCases) { item in
                let selected = model.mode == item
                Button {
                    guard !model.running else { return }
                    withAnimation(.smooth(duration: 0.22)) {
                        model.mode = item
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 12, weight: .semibold))
                        Text(item.title)
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(selected ? .white : .white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(
                        Capsule().fill(selected
                                       ? Theme.accent.opacity(0.85)
                                       : Color.white.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.running)
                .opacity(model.running && !selected ? 0.4 : 1)
            }
        }
    }

    private var separator: some View {
        Rectangle()
            .fill(Color.white.opacity(0.08))
            .frame(height: 0.5)
    }

    private func configRow<D: View>(_ title: String,
                                    @ViewBuilder detail: () -> D) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.7))
            Spacer(minLength: 8)
            detail()
                .frame(maxWidth: 170)
        }
        .frame(height: 46)
    }

    // MARK: - 保活

    private var keepAliveCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("静音音频保活")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                        Text("锁屏后进程更不容易被挂起")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    Spacer()
                    Toggle("", isOn: $model.keepAudioOn)
                        .labelsHidden()
                        .disabled(model.running)
                }

                if model.needsAlwaysUpgrade {
                    Button {
                        model.requestAlwaysAuthorization()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "location.badge.clock")
                                .font(.system(size: 11, weight: .semibold))
                            Text("当前是「使用期间」，点此升级为「始终允许」")
                                .font(.system(size: 11))
                        }
                        .foregroundStyle(Theme.warn)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(18)
        }
    }

    // MARK: - 日志

    private var logCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    withAnimation(.smooth(duration: 0.25)) {
                        logsExpanded.toggle()
                    }
                } label: {
                    HStack {
                        Text("运行日志")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer()
                        Text("\(model.logs.count)")
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.white.opacity(0.35))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.35))
                            .rotationEffect(.degrees(logsExpanded ? 0 : -90))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if logsExpanded {
                    if model.logs.isEmpty {
                        Text("暂无日志")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.3))
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(model.logs.suffix(60)) { entry in
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(entry.timestamp)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.28))
                                        Text(entry.text)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.white.opacity(0.6))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 124)
                        .scrollIndicators(.hidden)
                    }
                }
            }
            .padding(18)
        }
    }

    // MARK: - 主按钮

    private var actionButton: some View {
        PrimaryActionButton(
            title: model.running
                ? (model.role == .sender ? "停止共享" : "停止接收")
                : (model.role == .sender ? "开始共享" : "开始接收"),
            systemImage: model.running
                ? "stop.fill"
                : (model.role == .sender ? "location.fill" : "location.fill.viewfinder"),
            tint: model.running ? Theme.bad : Theme.accent
        ) {
            let generator = UIImpactFeedbackGenerator(style: .soft)
            generator.impactOccurred()
            model.toggle()
        }
    }
}
