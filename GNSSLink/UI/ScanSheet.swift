import SwiftUI

/// 扫描局域网接收端。点选结果直接回填到配置里。
struct ScanSheet: View {

    @ObservedObject var scanner: ReceiverScanner
    let port: Int
    let sid: String
    var onPick: (String) -> Void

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
            if !scanner.scanning, scanner.found.isEmpty, scanner.hint.isEmpty {
                scanner.scan(port: port, sid: sid)
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("扫描接收端")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                if !scanner.subnet.isEmpty {
                    Text(scanner.subnet)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.4))
                }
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
        if scanner.scanning {
            VStack(spacing: 12) {
                ProgressView().tint(Theme.accent)
                Text("正在探测局域网…")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !scanner.found.isEmpty {
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(scanner.found) { item in
                        Button {
                            onPick(item.id)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.ok)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.id)
                                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                                        .foregroundStyle(.white)
                                    Text(item.name)
                                        .font(.system(size: 11))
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
        } else {
            VStack(spacing: 10) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 24))
                    .foregroundStyle(Theme.warn)
                Text(scanner.hint)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            Button {
                scanner.scan(port: port, sid: sid)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.clockwise")
                    Text(scanner.scanning ? "扫描中…" : "重新扫描")
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(scanner.scanning ? 0.4 : 0.9))
                .frame(maxWidth: .infinity)
                .frame(height: 46)
            }
            .buttonStyle(.plain)
            .glassEffectContainerCompat(cornerRadius: 23)
            .disabled(scanner.scanning)

            Text("房间码 \(sid) · 端口 \(port)")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.28))
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 20)
    }
}
