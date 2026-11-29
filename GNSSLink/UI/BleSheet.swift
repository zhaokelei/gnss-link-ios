import SwiftUI

/// 蓝牙接收端选择面板。
///
/// 只列广播里带 GNSS Link 服务 UUID 或名字前缀的设备，
/// 避免把满屏的耳机、手表都倒给用户。
struct BleSheet: View {

    @ObservedObject var ble: BleLink
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            BackgroundGlow()

            VStack(spacing: 0) {
                header
                content
                footer
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if ble.poweredOn, ble.peers.isEmpty, !ble.scanning {
                ble.startScan()
            }
        }
        .onDisappear {
            ble.stopScan()
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("选择蓝牙接收端")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text(ble.poweredOn ? "需要 Android 端已打开蓝牙接收" : "蓝牙不可用")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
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
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    @ViewBuilder
    private var content: some View {
        if !ble.poweredOn {
            VStack(spacing: 10) {
                Image(systemName: "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size: 24))
                    .foregroundStyle(Theme.warn)
                Text(ble.lastError.isEmpty ? "请先在控制中心打开蓝牙" : ble.lastError)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if ble.peers.isEmpty {
            VStack(spacing: 12) {
                if ble.scanning {
                    ProgressView().tint(Theme.accent)
                    Text("正在搜索附近设备…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.6))
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 24))
                        .foregroundStyle(Theme.accent)
                    Text("没找到设备。请确认 Android 端已点「蓝牙接收」，两台设备相距 10 米内。")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(ble.peers) { peer in
                        Button {
                            ble.connect(peer)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.ok)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.name)
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(.white)
                                    Text("信号 \(peer.rssi) dBm")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.45))
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.3))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Color.white.opacity(0.06),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            Button {
                ble.startScan()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.clockwise")
                    Text(ble.scanning ? "搜索中…" : "重新搜索")
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(ble.scanning ? 0.4 : 0.9))
                .frame(maxWidth: .infinity)
                .frame(height: 46)
            }
            .buttonStyle(.plain)
            .glassEffectContainerCompat(cornerRadius: 23)
            .disabled(ble.scanning)

            Text("蓝牙无需同一网络 · 一帧约 200 字节")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.28))
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 20)
    }
}
