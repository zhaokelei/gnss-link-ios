import SwiftUI
import UniformTypeIdentifiers

/// 定位注入配置面板。
///
/// 这里把三个前置条件一次讲清楚，避免用户在失败后到处猜：
///   1. 开发者模式
///   2. 回环隧道（LocalDevVPN 等）
///   3. RPPairing 配对文件
struct InjectSetupSheet: View {

    @ObservedObject var injector: LocationInjector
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
                    title: "连接回环隧道",
                    detail: "LocalDevVPN 等工具，目标地址 10.7.0.1",
                    done: nil
                )
                stepRow(
                    index: 3,
                    title: "导入配对文件",
                    detail: injector.hasRecord ? "已导入" : "RPPairing 文件，iOS 26 及以下需要电脑生成",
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
            }
            .padding(18)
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

    // MARK: - 隧道说明

    private var tunnelCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("关于回环隧道")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))

                Text("iOS 不允许 App 直连本机的系统服务。必须有一条虚拟网卡把连接「反射」回来，系统才会认可。这不是普通 VPN，不会改变你的公网 IP。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)

                Text("可用工具：LocalDevVPN（免费，需美区账号）、Stash、Surge、Loon、sing-box、Shadowrocket。只要能把 10.7.0.1 走回环就行。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.42))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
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
